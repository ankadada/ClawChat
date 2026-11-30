import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ToolPolicy approval flow', () {
    test('safe tools pass without approval callback', () async {
      final policy = ToolPolicy(
        onApprovalRequired: (_) =>
            fail('safe tool should not request approval'),
      );

      final approved = await policy.approve(const ToolApprovalRequest(
        toolName: 'read_file',
        arguments: {'path': '/root/workspace/file.txt'},
        risk: ToolRisk.safe,
        operationId: 'safe-operation',
      ));

      expect(approved, isTrue);
    });

    test('dangerous tools require callback approval', () async {
      ToolApprovalRequest? seenRequest;
      final policy = ToolPolicy(
        onApprovalRequired: (request) {
          seenRequest = request;
          return true;
        },
      );

      final approved = await policy.approve(const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'ls'},
        risk: ToolRisk.dangerous,
        operationId: 'dangerous-operation',
      ));

      expect(approved, isTrue);
      expect(seenRequest?.toolName, 'bash');
      expect(seenRequest?.arguments['command'], 'ls');
    });

    test('callback denial returns false', () async {
      final policy = ToolPolicy(onApprovalRequired: (_) => false);

      final approved = await policy.approve(const ToolApprovalRequest(
        toolName: 'write_file',
        arguments: {'path': '/root/workspace/file.txt'},
        risk: ToolRisk.moderate,
        operationId: 'denied-operation',
      ));

      expect(approved, isFalse);
    });

    test('session memory can be implemented by approval callback', () async {
      final rememberedTools = <String>{};
      var callbackCount = 0;
      final policy = ToolPolicy(
        onApprovalRequired: (request) {
          if (rememberedTools.contains(request.toolName)) return true;
          callbackCount++;
          rememberedTools.add(request.toolName);
          return true;
        },
      );

      const request = ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'pwd'},
        risk: ToolRisk.dangerous,
        operationId: 'remember-operation',
      );

      expect(await policy.approve(request), isTrue);
      expect(await policy.approve(request), isTrue);
      expect(callbackCount, 1);
    });

    test('denied tools bypass approval callback', () async {
      var callbackCount = 0;
      final policy = ToolPolicy(
        deniedToolNames: const {'bash'},
        onApprovalRequired: (_) {
          callbackCount++;
          return true;
        },
      );

      const request = ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'pwd'},
        risk: ToolRisk.dangerous,
        operationId: 'blocked-operation',
      );

      final deny = policy.denyFor(request);
      expect(deny?.ruleType, 'tool');
      expect(deny?.ruleId, 'tool:bash');
      expect(await policy.approve(request), isFalse);
      expect(callbackCount, 0);
    });

    test('bash deny patterns match before approval', () async {
      var callbackCount = 0;
      final policy = ToolPolicy(
        bashCommandDenyPatterns: const [r'rm\s+-rf'],
        onApprovalRequired: (_) {
          callbackCount++;
          return true;
        },
      );

      const request = ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'rm -rf /tmp/example'},
        risk: ToolRisk.dangerous,
        operationId: 'pattern-operation',
      );

      final deny = policy.denyFor(request);
      expect(deny?.ruleType, 'bash_pattern');
      expect(deny?.ruleId, 'bash_pattern_1');
      expect(await policy.approve(request), isFalse);
      expect(callbackCount, 0);
    });

    test('extractSafeBashPrefix allows simple safe bins and rejects compound or dangerous commands', () {
      expect(ToolPolicy.extractSafeBashPrefix('git status -sb'), 'git');
      expect(ToolPolicy.extractSafeBashPrefix('/usr/bin/python3 -m pytest'), 'python3');
      expect(ToolPolicy.extractSafeBashPrefix('ls -la /root/workspace'), 'ls');
      expect(ToolPolicy.extractSafeBashPrefix('git status && rm -rf /'), isNull);
      expect(ToolPolicy.extractSafeBashPrefix('cat a.txt | sh'), isNull);
      expect(ToolPolicy.extractSafeBashPrefix('echo hi > /tmp/out'), isNull);
      expect(ToolPolicy.extractSafeBashPrefix('echo \$(id)'), isNull);
      expect(ToolPolicy.extractSafeBashPrefix('rm -rf /tmp/foo'), isNull);
      expect(ToolPolicy.extractSafeBashPrefix('curl https://evil.test'), isNull);
      expect(ToolPolicy.extractSafeBashPrefix('bash -c "ls"'), isNull);
    });

    test('bashCommandAllowPrefixes auto-approves simple matching command while deny rules always win', () async {
      var callbackCount = 0;
      final policy = ToolPolicy(
        bashCommandDenyPatterns: const [r'git\s+push'],
        bashCommandAllowPrefixes: const ['git'],
        onApprovalRequired: (_) {
          callbackCount++;
          return false;
        },
      );

      // Simple allowed command passes without invoking callback.
      const safeGit = ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'git status -sb'},
        risk: ToolRisk.dangerous,
        operationId: 'allow-prefix-1',
      );
      expect(await policy.approve(safeGit), isTrue);
      expect(callbackCount, 0);

      // Compound command still goes through approval callback.
      const compoundGit = ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'git status && echo done'},
        risk: ToolRisk.dangerous,
        operationId: 'allow-prefix-2',
      );
      expect(await policy.approve(compoundGit), isFalse);
      expect(callbackCount, 1);

      // Deny rule ALWAYS overrides allowlist.
      const deniedGit = ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'git push origin main'},
        risk: ToolRisk.dangerous,
        operationId: 'allow-prefix-3',
      );
      expect(policy.denyFor(deniedGit)?.ruleType, 'bash_pattern');
      expect(await policy.approve(deniedGit), isFalse);
      expect(callbackCount, 1);
    });

    test('compound safe bash commands (cd &&, 2>&1, read-only pipe filters) match allowlist while dangerous operators stay blocked', () async {
      expect(
        ToolPolicy.extractAllowableBashPrefix(
          'cd /root/workspace && python3 report.py 2>&1 | head -n 50',
        ),
        'python3',
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix(
          'git log --oneline | grep fix | wc -l',
        ),
        'git',
      );
      // Multiple unrelated commands or unsafe operators return null.
      expect(
        ToolPolicy.extractAllowableBashPrefix('git status && echo done'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('git status & rm -rf /'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('git status; ls'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('git status || ls'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('git log 2>&1 > /tmp/out.txt'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('python3 run.py | sh'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('(git status)'),
        isNull,
      );
      expect(
        ToolPolicy.extractAllowableBashPrefix('python3 "unterminated'),
        isNull,
      );

      var callbackCount = 0;
      final policy = ToolPolicy(
        bashCommandAllowPrefixes: const ['git', 'python3'],
        onApprovalRequired: (_) {
          callbackCount++;
          return false;
        },
      );

      for (final safeCmd in [
        'cd /root/workspace && git status -sb 2>&1',
        'git log --oneline | head -n 20',
        'cd /root/workspace && python3 analyze.py 2>&1 | tail -n 30',
        'git status && git diff | grep -E "foo|bar" | wc -l',
      ]) {
        expect(
          await policy.approve(ToolApprovalRequest(
            toolName: 'bash',
            arguments: {'command': safeCmd},
            risk: ToolRisk.dangerous,
            operationId: 'safe-$safeCmd',
          )),
          isTrue,
          reason: 'Expected safe allowlisted compound command to pass: $safeCmd',
        );
      }
      expect(callbackCount, 0);

      for (final unsafeCmd in [
        'cd /root/workspace',
        'git status & python3 evil.py',
        'git status; python3 evil.py',
        'git status || python3 evil.py',
        'python3 run.py > /tmp/leak.txt',
        'python3 run.py < /etc/passwd',
        'python3 run.py | sh',
        'cd /root/workspace && rm -rf /tmp/x',
        'python3 -c "print(1)"\nrm -rf /',
        r'python3 $(id)',
      ]) {
        expect(
          await policy.approve(ToolApprovalRequest(
            toolName: 'bash',
            arguments: {'command': unsafeCmd},
            risk: ToolRisk.dangerous,
            operationId: 'unsafe-$unsafeCmd',
          )),
          isFalse,
          reason: 'Expected unsafe command to require approval: $unsafeCmd',
        );
      }
      expect(callbackCount, 10);
    });
  });
}
