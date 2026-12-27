import 'package:cet_app/ai/acp/acp_agents.dart';
import 'package:flutter_test/flutter_test.dart';

AcpHost _host({
  String pathEnv = '/usr/bin:/bin',
  Set<String> files = const {},
  bool isWindows = false,
}) => AcpHost(
  home: isWindows ? 'C:\\Users\\me' : '/Users/me',
  pathEnv: pathEnv,
  exists: files.contains,
  isWindows: isWindows,
);

void main() {
  test('目录里有 Claude Code、Codex、Gemini CLI，只有 Gemini 标为未验证', () {
    expect(acpCatalog.map((s) => s.id), ['claude', 'codex', 'gemini']);
    expect(acpCatalog.map((s) => s.binary), [
      'claude-agent-acp',
      'codex-acp',
      'gemini',
    ]);
    expect(acpCatalog.where((s) => s.unverified).map((s) => s.id), ['gemini']);
    expect(acpCatalog.last.args, ['--experimental-acp']);
    for (final spec in acpCatalog) {
      expect(spec.installHint, startsWith('npm i -g '));
    }
  });

  test('augmentPath 保留原顺序，补上常用目录，去掉重复', () {
    final result = augmentPath(
      '/usr/bin:/bin:/usr/local/bin',
      '/Users/me',
      false,
    );
    expect(result.split(':'), [
      '/usr/bin',
      '/bin',
      '/usr/local/bin',
      '/Users/me/.local/bin',
      '/opt/homebrew/bin',
      '/Users/me/.npm-global/bin',
      '/Users/me/bin',
    ]);
  });

  test('augmentPath 对空 PATH 也能给出补充目录，忽略空段', () {
    final result = augmentPath('::', '/Users/me', false);
    expect(result.split(':').first, '/Users/me/.local/bin');
    expect(result.split(':').where((d) => d.isEmpty), isEmpty);
  });

  test('augmentPath 在 Windows 上用分号，并补 AppData 下的 npm 目录', () {
    final result = augmentPath(r'C:\Windows', r'C:\Users\me', true);
    final dirs = result.split(';');
    expect(dirs.first, r'C:\Windows');
    expect(dirs, contains(r'C:\Users\me\AppData\Roaming\npm'));
  });

  test('detectAcpAgents：在补充目录里找到的 agent 带上路径，找不到的为空', () {
    final found = detectAcpAgents(
      _host(files: {'/opt/homebrew/bin/codex-acp'}),
    );
    final codex = found.firstWhere((d) => d.spec.id == 'codex');
    expect(codex.found, isTrue);
    expect(codex.path, '/opt/homebrew/bin/codex-acp');

    final claude = found.firstWhere((d) => d.spec.id == 'claude');
    expect(claude.found, isFalse);
    expect(claude.path, isNull);
  });

  test('detectAcpAgents：PATH 里已有的目录优先于补充目录', () {
    final found = detectAcpAgents(
      _host(
        pathEnv: '/custom/bin',
        files: {'/custom/bin/gemini', '/usr/local/bin/gemini'},
      ),
    );
    final gemini = found.firstWhere((d) => d.spec.id == 'gemini');
    expect(gemini.path, '/custom/bin/gemini');
  });

  test('detectAcpAgents：Windows 依次试 .cmd、.exe、无后缀', () {
    final found = detectAcpAgents(
      _host(
        isWindows: true,
        files: {r'C:\Users\me\AppData\Roaming\npm\codex-acp.cmd'},
      ),
    );
    final codex = found.firstWhere((d) => d.spec.id == 'codex');
    expect(codex.path, r'C:\Users\me\AppData\Roaming\npm\codex-acp.cmd');
  });

  test('detectAcpAgents 可以换成自定义目录表', () {
    const custom = [
      AcpAgentSpec(
        id: 'x',
        name: 'X',
        binary: 'x-acp',
        installHint: 'install x',
      ),
    ];
    final found = detectAcpAgents(
      _host(files: {'/usr/bin/x-acp'}),
      catalog: custom,
    );
    expect(found.single.spec.name, 'X');
    expect(found.single.found, isTrue);
  });
}
