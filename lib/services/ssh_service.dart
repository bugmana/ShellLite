import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:dartssh2/dartssh2.dart';
import '../config/app_config.dart';
import '../models/auth_method.dart';
import '../models/server_profile.dart';
import 'key_parser.dart';
import 'ssh_socket_factory.dart';
import 'storage_service.dart';

enum SSHConnectionState {
  disconnected,
  connecting,
  connected,
  error,
}

class SSHService {
  static final _tmuxSanitizeRegex = RegExp(r'[^a-zA-Z0-9_\-]');

  /// Builds the persistent tmux startup command with mouse scrolling support enabled.
  /// Executed via SSH exec with a PTY so tmux starts directly without racing the
  /// remote interactive login shell's prompt/banner initialization.
  static String buildTmuxCommand(String? rawSessionName) {
    final rawName = rawSessionName?.trim();
    final sessionName = (rawName != null && rawName.isNotEmpty)
        ? rawName.replaceAll(_tmuxSanitizeRegex, '_')
        : 'shelllite';

    // tmux new-session -A -s <name>:
    // -A: attaches to existing session if it exists, or creates a new session named <name>.
    // Wrapped in POSIX `sh -lc` so it works across bash/zsh/fish/tcsh and loads profile PATH,
    // and falls back to the user's login shell if tmux is not installed.
    final script =
        'PATH="\$PATH:/usr/local/bin:/opt/homebrew/bin:\$HOME/.local/bin"; '
        'export PATH; '
        'if command -v tmux >/dev/null 2>&1; then '
        'tmux set -g mouse on 2>/dev/null; '
        'exec tmux new-session -A -s "$sessionName" \\; set -g mouse on; '
        'else '
        'printf "\\r\\n\\033[33m[ShellLite] Notice: tmux is not installed on this host. Falling back to default shell.\\033[0m\\r\\n"; '
        'exec "\${SHELL:-/bin/sh}" -l; '
        'fi';
    return "sh -lc '$script'";
  }

  final StorageService _storageService;

  SSHService({StorageService? storageService})
      : _storageService = storageService ?? StorageService();
  SSHClient? _client;
  SSHSession? _shellSession;
  SSHConnectionState _state = SSHConnectionState.disconnected;
  String? _lastError;

  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;

  int _terminalWidth = TerminalConfig.defaultWidth;
  int _terminalHeight = TerminalConfig.defaultHeight;
  int _pixelWidth = 0;
  int _pixelHeight = 0;

  int _connectionEpoch = 0;

  SSHConnectionState get state => _state;
  String? get lastError => _lastError;
  bool get isConnected => _state == SSHConnectionState.connected;
  bool get isSocketAlive =>
      _client != null && !_client!.isClosed && _shellSession != null;
  SSHClient? get client => _client;
  int get terminalWidth => _terminalWidth;
  int get terminalHeight => _terminalHeight;

  final List<int> _inputBuffer = [];
  static const int _maxInputBufferSize = 256;
  static const Duration _shellReadySettleDelay = Duration(milliseconds: 250);
  static const Duration _shellReadyMaxWait = Duration(milliseconds: 1500);

  Timer? _startupSettleTimer;
  Timer? _startupMaxWaitTimer;
  String? _pendingStartupCommand;

  /// Proactively probes the SSH connection with a keep-alive message to detect
  /// half-open / zombie sockets after waking from sleep.
  Future<bool> probeConnection(
      {Duration timeout = const Duration(seconds: 2)}) async {
    if (_client == null || _client!.isClosed || _shellSession == null) {
      return false;
    }
    try {
      await _client!.ping().timeout(timeout);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> connect({
    required ServerProfile profile,
    required int terminalWidth,
    required int terminalHeight,
    int pixelWidth = 0,
    int pixelHeight = 0,
    required void Function(String output) onOutput,
    required void Function(SSHConnectionState state, String? error)
        onStateChange,
    StorageService? storageService,
  }) async {
    await disconnect();
    final currentEpoch = ++_connectionEpoch;

    _terminalWidth = terminalWidth > 0 ? terminalWidth : _terminalWidth;
    _terminalHeight = terminalHeight > 0 ? terminalHeight : _terminalHeight;
    _pixelWidth = pixelWidth >= 0 ? pixelWidth : 0;
    _pixelHeight = pixelHeight >= 0 ? pixelHeight : 0;
    _state = SSHConnectionState.connecting;
    _lastError = null;
    onStateChange(_state, null);

    try {
      final storage = storageService ?? _storageService;
      final auth = profile.authMethod;
      String? password;
      List<SSHKeyPair>? keyPairs;

      if (auth is NoAuth) {
        // Connects without a stored password or private key (e.g. SSH "none" / Tailscale SSH).
      } else if (auth is PasswordAuth) {
        password = await storage.retrieveCredential(auth.credentialTag);
        if (password == null || password.isEmpty) {
          throw Exception('No password found for server profile.');
        }
      } else if (auth is SSHKeyAuth) {
        final pem = await storage.retrieveCredential(auth.privateKeyTag);
        if (pem == null || pem.isEmpty) {
          throw Exception('No private key found for server profile.');
        }
        String? keyPassphrase;
        if (auth.passphraseTag != null) {
          keyPassphrase = await storage.retrieveCredential(auth.passphraseTag!);
        }
        keyPairs = SSHKeyParser.parse(pem, passphrase: keyPassphrase);
      }

      final socket = await SSHSocketFactory.connect(
        host: profile.host,
        port: profile.port,
        timeout: SSHConfig.connectTimeout,
      );

      if (currentEpoch != _connectionEpoch) {
        socket.destroy();
        return;
      }

      _client = SSHClient(
        socket,
        username: profile.username,
        onPasswordRequest: password != null ? () => password! : null,
        onUserInfoRequest: password != null
            ? (request) => request.prompts.map((_) => password!).toList()
            : null,
        identities: keyPairs,
        keepAliveInterval: SSHConfig.keepAliveInterval,
        onVerifyHostKey: (String type, Uint8List fingerprintBytes) async {
          final fp = utf8.decode(fingerprintBytes);
          final knownFp = await storage.getKnownHostFingerprint(
            profile.host,
            profile.port,
          );
          if (knownFp == null) {
            // TOFU (Trust-On-First-Use): Store fingerprint on initial connection
            await storage.saveKnownHostFingerprint(
              profile.host,
              profile.port,
              fp,
            );
            return true;
          }
          // Enforce strict matching to prevent MITM attacks
          return knownFp == fp;
        },
      );

      await _client!.authenticated;

      if (currentEpoch != _connectionEpoch) {
        _client?.close();
        _client = null;
        return;
      }

      final requestedWidth = _terminalWidth;
      final requestedHeight = _terminalHeight;
      final requestedPixelWidth = _pixelWidth;
      final requestedPixelHeight = _pixelHeight;

      final ptyConfig = SSHPtyConfig(
        type: 'xterm-256color',
        width: requestedWidth,
        height: requestedHeight,
        pixelWidth: requestedPixelWidth,
        pixelHeight: requestedPixelHeight,
      );

      String? deferredShellCommand;
      if (profile.persistSession) {
        final tmuxCmd = buildTmuxCommand(profile.tmuxSessionName);
        try {
          _shellSession = await _client!.execute(tmuxCmd, pty: ptyConfig);
        } catch (_) {
          // Fallback for restricted SSH servers that disallow exec channels.
          _shellSession = await _client!.shell(pty: ptyConfig);
          deferredShellCommand = tmuxCmd;
        }
      } else {
        _shellSession = await _client!.shell(pty: ptyConfig);
        final initialCmd = profile.initialCommand?.trim();
        if (initialCmd != null && initialCmd.isNotEmpty) {
          deferredShellCommand = initialCmd;
        }
      }

      if (currentEpoch != _connectionEpoch) {
        await disconnect();
        return;
      }

      _state = SSHConnectionState.connected;
      onStateChange(_state, null);

      if (currentEpoch != _connectionEpoch || _shellSession == null) return;

      // Sync dimensions only if layout/keyboard resized while the channel was opening.
      if (_terminalWidth != requestedWidth ||
          _terminalHeight != requestedHeight ||
          _pixelWidth != requestedPixelWidth ||
          _pixelHeight != requestedPixelHeight) {
        resizeTerminal(
          _terminalWidth,
          _terminalHeight,
          _pixelWidth,
          _pixelHeight,
        );
      }

      if (deferredShellCommand != null) {
        _scheduleShellStartupCommand(currentEpoch, deferredShellCommand);
      }

      // Decode stream using stateful Utf8Decoder to prevent multi-byte UTF-8 character
      // truncation/corruption across packet boundaries in long sessions and TUI apps.
      _stdoutSub = _shellSession!.stdout
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((data) {
        _noteShellOutputForStartup(currentEpoch);
        onOutput(data);
      });

      _stderrSub = _shellSession!.stderr
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((data) {
        onOutput(data);
      });

      final currentSession = _shellSession!;
      final currentClient = _client!;

      currentSession.done.then((_) {
        _handleRemoteClosed(currentEpoch, onStateChange);
      }).catchError((Object e) {
        _handleRemoteClosed(currentEpoch, onStateChange, error: e);
      });

      currentClient.done.then((_) {
        _handleRemoteClosed(currentEpoch, onStateChange);
      }).catchError((Object e) {
        _handleRemoteClosed(currentEpoch, onStateChange, error: e);
      });

      if (_pendingStartupCommand == null) {
        _flushInputBuffer();
      }
    } catch (e) {
      if (currentEpoch != _connectionEpoch) return;
      await disconnect();
      _state = SSHConnectionState.error;
      _lastError = e.toString();
      onStateChange(_state, _lastError);
    }
  }

  void _handleRemoteClosed(
    int epoch,
    void Function(SSHConnectionState state, String? error) onStateChange, {
    Object? error,
  }) {
    if (epoch != _connectionEpoch) return;
    final errorMessage = error?.toString();
    unawaited(disconnect());
    if (errorMessage != null) {
      _state = SSHConnectionState.error;
      _lastError = errorMessage;
      onStateChange(_state, _lastError);
    } else {
      _state = SSHConnectionState.disconnected;
      onStateChange(_state, null);
    }
  }

  void _cancelPendingStartupCommand() {
    _startupSettleTimer?.cancel();
    _startupSettleTimer = null;
    _startupMaxWaitTimer?.cancel();
    _startupMaxWaitTimer = null;
    _pendingStartupCommand = null;
  }

  void _scheduleShellStartupCommand(int epoch, String command) {
    _cancelPendingStartupCommand();
    _pendingStartupCommand = command;
    _startupMaxWaitTimer = Timer(_shellReadyMaxWait, () {
      _flushPendingStartupCommand(epoch);
    });
  }

  void _noteShellOutputForStartup(int epoch) {
    if (_pendingStartupCommand == null || epoch != _connectionEpoch) return;
    _startupSettleTimer?.cancel();
    _startupSettleTimer = Timer(_shellReadySettleDelay, () {
      _flushPendingStartupCommand(epoch);
    });
  }

  void _flushPendingStartupCommand(int epoch) {
    final command = _pendingStartupCommand;
    _cancelPendingStartupCommand();
    if (command == null || epoch != _connectionEpoch) return;
    sendInput('$command\r');
    _flushInputBuffer();
  }

  void _flushInputBuffer() {
    if (_inputBuffer.isEmpty || _shellSession == null || !isConnected) return;
    final buffered = List<int>.from(_inputBuffer);
    _inputBuffer.clear();
    try {
      _shellSession!.write(Uint8List.fromList(buffered));
    } catch (_) {}
  }

  void sendInput(String text) {
    final bytes = utf8.encode(text);
    if (_shellSession != null && isConnected) {
      _shellSession!.write(Uint8List.fromList(bytes));
    } else if (_state == SSHConnectionState.connecting) {
      if (_inputBuffer.length + bytes.length <= _maxInputBufferSize) {
        _inputBuffer.addAll(bytes);
      }
    }
  }

  void resizeTerminal(int width, int height,
      [int pixelWidth = 0, int pixelHeight = 0]) {
    if (width > 0) _terminalWidth = width;
    if (height > 0) _terminalHeight = height;
    if (pixelWidth >= 0) _pixelWidth = pixelWidth;
    if (pixelHeight >= 0) _pixelHeight = pixelHeight;

    if (_shellSession != null && isConnected) {
      try {
        _shellSession!.resizeTerminal(
          _terminalWidth,
          _terminalHeight,
          _pixelWidth,
          _pixelHeight,
        );
      } catch (_) {}
    }
  }

  Future<void> disconnect() async {
    _connectionEpoch++;
    _cancelPendingStartupCommand();
    _inputBuffer.clear();

    final stdoutSub = _stdoutSub;
    final stderrSub = _stderrSub;
    final shellSession = _shellSession;
    final client = _client;

    _stdoutSub = null;
    _stderrSub = null;
    _shellSession = null;
    _client = null;

    if (_state != SSHConnectionState.error) {
      _state = SSHConnectionState.disconnected;
    }

    await stdoutSub?.cancel();
    await stderrSub?.cancel();
    try {
      shellSession?.close();
    } catch (_) {}
    try {
      client?.close();
    } catch (_) {}
  }
}
