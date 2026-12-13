import 'package:flutter_test/flutter_test.dart';
import 'package:shell_lite/services/ssh_service.dart';

void main() {
  test(
      'tmux startup uses POSIX login shell wrapper, quotes sanitized names, enables mouse, and falls back to login shell',
      () {
    final command = SSHService.buildTmuxCommand(' my session; rm -rf / ');
    expect(command, startsWith("sh -lc '"));
    expect(command, endsWith("'"));
    expect(command, contains('-s "my_session__rm_-rf__"'));
    expect(command, contains('tmux set -g mouse on'));
    expect(command, contains('command -v tmux'));
    expect(command, contains('else'));
    expect(command, contains(r'exec "${SHELL:-/bin/sh}" -l'));
    expect(SSHService.buildTmuxCommand('   '), contains('-s "shelllite"'));
  });
}
