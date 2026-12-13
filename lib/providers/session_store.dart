import '../services/terminal_selection_controller.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';
import '../config/app_config.dart';
import '../models/server_profile.dart';
import '../services/ssh_service.dart';
import '../services/storage_service.dart';
import '../services/terminal_mouse_handler.dart';

class OpenSession {
  final String id;
  ServerProfile profile;
  final Terminal terminal;
  final TerminalController controller;
  final SSHService sshService;
  SSHConnectionState connectionState;
  bool wasConnected;
  int? autoReconnectCountdown;
  int autoReconnectAttempts;
  bool autoReconnectCancelled;
  Timer? autoReconnectTimer;

  OpenSession({
    required this.id,
    required this.profile,
    required this.terminal,
    required this.controller,
    required this.sshService,
    this.connectionState = SSHConnectionState.disconnected,
    this.wasConnected = false,
    this.autoReconnectCountdown,
    this.autoReconnectAttempts = 0,
    this.autoReconnectCancelled = false,
    this.autoReconnectTimer,
  });
}

class SessionStore extends ChangeNotifier {
  final StorageService _storageService;
  OpenSession? _session;

  SessionStore({StorageService? storageService})
      : _storageService = storageService ?? StorageService();

  String? get activeSessionId => _session?.id;
  OpenSession? get activeSession => _session;

  bool hasActiveSession(String profileId) => _session?.id == profileId;
  bool hasOpenSession(String profileId) => _session?.id == profileId;

  bool isSessionConnected(String profileId) {
    final session = getSession(profileId);
    if (session == null) return false;
    return session.connectionState == SSHConnectionState.connected ||
        session.connectionState == SSHConnectionState.connecting;
  }

  OpenSession? getSession(String profileId) =>
      _session?.id == profileId ? _session : null;

  bool _isAppBackgrounded = false;
  bool get isAppBackgrounded => _isAppBackgrounded;

  void setAppBackgrounded(bool backgrounded) {
    if (_isAppBackgrounded == backgrounded) return;
    _isAppBackgrounded = backgrounded;
    if (backgrounded && _session != null) {
      // Pause any active auto-reconnect countdown timer while app is asleep.
      _cancelAutoReconnectTimer(_session!);
    }
  }

  /// Checks and recovers the active SSH socket when Android/iOS returns to foreground.
  Future<void> handleAppResumed() async {
    setAppBackgrounded(false);
    final session = _session;
    if (session == null) return;

    if (session.connectionState == SSHConnectionState.connected) {
      if (!session.sshService.isSocketAlive) {
        await _recoverDeadSession(session);
        return;
      }

      // Active ping probe to detect zombie / half-open TCP sockets killed by OS while asleep.
      final isAlive = await session.sshService.probeConnection();
      if (!isAlive &&
          _session == session &&
          session.connectionState == SSHConnectionState.connected) {
        await _recoverDeadSession(session);
      }
    } else if (session.connectionState == SSHConnectionState.disconnected ||
        session.connectionState == SSHConnectionState.error) {
      // Socket was disconnected while user was away: auto-reconnect cleanly on resume.
      await reconnectSession(session.id, isManual: true);
    }
  }

  Future<void> _recoverDeadSession(OpenSession session) async {
    await session.sshService.disconnect();
    if (_session != session) return;
    updateSessionConnectionState(
      session.id,
      SSHConnectionState.disconnected,
      wasConnected: true,
      triggerAutoReconnect: true,
    );
  }

  OpenSession getOrCreateSession(
    ServerProfile profile, {
    int? initialWidth,
    int? initialHeight,
  }) {
    final existing = _session;
    if (existing != null && existing.id != profile.id) {
      closeSession(existing.id);
    }

    if (_session != null && _session!.id == profile.id) {
      final existingSession = _session!;
      existingSession.profile = profile;
      if (existingSession.connectionState == SSHConnectionState.disconnected ||
          existingSession.connectionState == SSHConnectionState.error) {
        reconnectSession(existingSession.id, isManual: true);
      }
      notifyListeners();
      return existingSession;
    }

    final terminal = Terminal(
      maxLines: TerminalConfig.maxScrollbackLines,
      mouseHandler: const ShellLiteMouseHandler(),
    );
    if (initialWidth != null &&
        initialWidth > 0 &&
        initialHeight != null &&
        initialHeight > 0) {
      terminal.resize(initialWidth, initialHeight);
    }
    final controller = TerminalSelectionController(terminal);
    final sshService = SSHService(storageService: _storageService);

    terminal.onOutput = (data) {
      sshService.sendInput(data);
    };

    terminal.onResize = (width, height, pw, ph) {
      sshService.resizeTerminal(width, height, pw, ph);
    };

    final session = OpenSession(
      id: profile.id,
      profile: profile,
      terminal: terminal,
      controller: controller,
      sshService: sshService,
      connectionState: SSHConnectionState.connecting,
    );

    _session = session;
    notifyListeners();

    unawaited(_connectSession(session));
    return session;
  }

  Future<void> _connectSession(OpenSession session) async {
    // Only write "Connecting..." to terminal on the initial connection attempt.
    // For auto-reconnects, connection state is shown cleanly in the AppBar.
    if (!session.wasConnected) {
      session.terminal.write(
        '\r\n\x1b[38;2;139;148;158mConnecting to \x1b[38;2;88;166;255m${session.profile.username}@${session.profile.host}\x1b[38;2;110;118;129m:\x1b[38;2;88;166;255m${session.profile.port}\x1b[38;2;139;148;158m...\x1b[0m\r\n',
      );
    }

    final width = session.terminal.viewWidth > 0
        ? session.terminal.viewWidth
        : TerminalConfig.defaultWidth;
    final height = session.terminal.viewHeight > 0
        ? session.terminal.viewHeight
        : TerminalConfig.defaultHeight;

    await session.sshService.connect(
      profile: session.profile,
      terminalWidth: width,
      terminalHeight: height,
      storageService: _storageService,
      onOutput: (output) {
        if (_session != session) return;
        session.terminal.write(output);
      },
      onStateChange: (state, error) {
        if (_session != session) return;
        session.connectionState = state;
        if (state == SSHConnectionState.connected) {
          final wasReconnecting = session.wasConnected;
          session.wasConnected = true;
          session.autoReconnectAttempts = 0;
          session.autoReconnectCancelled = false;
          _cancelAutoReconnectTimer(session);
          if (!wasReconnecting) {
            session.terminal.write(
              '\x1b[38;2;63;185;80m✔ Connected to ${session.profile.displayName}\x1b[0m\r\n\r\n',
            );
          }
        } else if (state == SSHConnectionState.error && error != null) {
          // If this is the initial connection attempt, write the error to the terminal.
          // For active sessions auto-reconnecting, don't pollute the terminal buffer with red text;
          // error and reconnecting states are shown cleanly in the AppBar.
          if (!session.wasConnected) {
            session.terminal.write(
              '\r\n\x1b[38;2;248;81;73m✖ Connection failed: $error\x1b[0m\r\n',
            );
          }
          _scheduleAutoReconnect(session);
        } else if (state == SSHConnectionState.disconnected) {
          if (!session.wasConnected) {
            session.terminal.write(
              '\r\n\x1b[38;2;139;148;158mSession closed.\x1b[0m\r\n',
            );
          }
          _scheduleAutoReconnect(session);
        }
        notifyListeners();
      },
    );
  }

  void _cancelAutoReconnectTimer(OpenSession session) {
    session.autoReconnectTimer?.cancel();
    session.autoReconnectTimer = null;
    session.autoReconnectCountdown = null;
  }

  void cancelAutoReconnect(String sessionId) {
    final session = getSession(sessionId);
    if (session == null) return;
    _cancelAutoReconnectTimer(session);
    session.autoReconnectCancelled = true;
    if (session.connectionState == SSHConnectionState.connecting) {
      unawaited(session.sshService.disconnect());
      session.connectionState = SSHConnectionState.disconnected;
    }
    notifyListeners();
  }

  void triggerAutoReconnect(String sessionId) {
    final session = getSession(sessionId);
    if (session == null) return;
    session.autoReconnectCancelled = false;
    _scheduleAutoReconnect(session);
  }

  void _scheduleAutoReconnect(OpenSession session) {
    if (!session.wasConnected) return;
    if (session.autoReconnectCancelled) return;
    if (_isAppBackgrounded) {
      // Don't burn through retries while the app is in background.
      // Reconnect cleanly when the app resumes.
      return;
    }
    if (session.autoReconnectAttempts >= SSHConfig.maxAutoReconnectAttempts) {
      _cancelAutoReconnectTimer(session);
      return;
    }

    _cancelAutoReconnectTimer(session);

    // Initial drop: reconnect asynchronously on the next microtask to avoid
    // re-entering SSHService.connect() from inside its own state callback.
    if (session.autoReconnectAttempts == 0) {
      session.autoReconnectAttempts = 1;
      notifyListeners();
      Future.microtask(() {
        if (_session != session ||
            session.autoReconnectCancelled ||
            _isAppBackgrounded) {
          return;
        }
        if (session.connectionState == SSHConnectionState.disconnected ||
            session.connectionState == SSHConnectionState.error) {
          unawaited(reconnectSession(session.id));
        }
      });
      return;
    }

    // Subsequent drops/failures: short backoff (3 seconds)
    session.autoReconnectAttempts++;
    session.autoReconnectCountdown = SSHConfig.autoReconnectDelay.inSeconds;
    notifyListeners();

    session.autoReconnectTimer =
        Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_session != session) {
        timer.cancel();
        return;
      }
      if (session.autoReconnectCountdown == null ||
          session.autoReconnectCountdown! <= 1) {
        _cancelAutoReconnectTimer(session);
        if (!session.autoReconnectCancelled &&
            (session.connectionState == SSHConnectionState.disconnected ||
                session.connectionState == SSHConnectionState.error)) {
          unawaited(reconnectSession(session.id));
        }
      } else {
        session.autoReconnectCountdown = session.autoReconnectCountdown! - 1;
        notifyListeners();
      }
    });
  }

  Future<void> reconnectSession(String sessionId, {bool isManual = false}) async {
    final session = getSession(sessionId);
    if (session == null) return;
    if (session.connectionState == SSHConnectionState.connecting) return;
    _cancelAutoReconnectTimer(session);
    if (isManual) {
      session.autoReconnectAttempts = 0;
    }
    session.autoReconnectCancelled = false;
    session.connectionState = SSHConnectionState.connecting;
    notifyListeners();
    await _connectSession(session);
  }

  void closeSession(String sessionId) {
    final session = getSession(sessionId);
    if (session != null) {
      _session = null;
      _cancelAutoReconnectTimer(session);
      unawaited(session.sshService.disconnect());
      session.controller.dispose();
    }
    notifyListeners();
  }

  void updateSessionConnectionState(
    String sessionId,
    SSHConnectionState state, {
    bool? wasConnected,
    bool triggerAutoReconnect = false,
  }) {
    final session = getSession(sessionId);
    if (session != null) {
      session.connectionState = state;
      if (wasConnected != null) {
        session.wasConnected = wasConnected;
      }
      if (triggerAutoReconnect) {
        session.autoReconnectAttempts = 0;
        session.autoReconnectCancelled = false;
        _scheduleAutoReconnect(session);
      } else {
        _cancelAutoReconnectTimer(session);
      }
      notifyListeners();
    }
  }

  @override
  void dispose() {
    final session = _session;
    _session = null;
    if (session != null) {
      _cancelAutoReconnectTimer(session);
      unawaited(session.sshService.disconnect());
      session.controller.dispose();
    }
    super.dispose();
  }
}
