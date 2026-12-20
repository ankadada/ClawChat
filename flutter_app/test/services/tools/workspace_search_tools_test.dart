import 'dart:convert';
import 'dart:typed_data';

import 'package:clawchat/services/tools/workspace_search_tools.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Map<String, dynamic> dirEntry(String name, String path) => {
        'name': name,
        'path': path,
        'isDirectory': true,
        'isSymbolicLink': false,
        'sizeBytes': 0,
        'modifiedEpochMs': 0,
      };

  Map<String, dynamic> fileEntry(String name, String path, int size) => {
        'name': name,
        'path': path,
        'isDirectory': false,
        'isSymbolicLink': false,
        'sizeBytes': size,
        'modifiedEpochMs': 0,
      };

  Map<String, dynamic> symlinkEntry(String name, String path) => {
        'name': name,
        'path': path,
        'isDirectory': false,
        'isSymbolicLink': true,
        'sizeBytes': 0,
        'modifiedEpochMs': 0,
      };

  group('ListDirTool', () {
    test('is read-only and lists sorted directory entries', () async {
      final tool = ListDirTool(
        listDirectory: ({required path, allowedRoots, maxEntries = 200}) async {
          expect(path, '/root/workspace');
          expect(allowedRoots, contains('/root/workspace'));
          return {
            'entries': [
              fileEntry('b.txt', '/root/workspace/b.txt', 12),
              dirEntry('src', '/root/workspace/src'),
              symlinkEntry('link', '/root/workspace/link'),
            ],
            'truncated': false,
          };
        },
      );

      expect(tool.isMutating, isFalse);
      final out = await tool.execute(const {});
      expect(out, 'src/\nb.txt (12 bytes)\nlink -> (symlink)');
    });

    test('rejects path traversal outside /root/workspace', () async {
      final tool = ListDirTool(
        listDirectory: ({required path, allowedRoots, maxEntries = 200}) async {
          fail('Should not invoke native listing for traversal path');
        },
      );

      final out = await tool.execute(const {'path': '../etc'});
      expect(out, contains('Path traversal'));
    });
  });

  group('GrepTool', () {
    test('is read-only, recurses directories, skips .git/symlinks/binary',
        () async {
      final files = <String, Uint8List>{
        '/root/workspace/lib/main.dart':
            Uint8List.fromList(utf8.encode('void main() {\n  // TODO fix\n}\n')),
        '/root/workspace/bin.dat': Uint8List.fromList([0x41, 0x00, 0x42]),
      };
      final tool = GrepTool(
        listDirectory: ({required path, allowedRoots, maxEntries = 200}) async {
          if (path == '/root/workspace') {
            return {
              'entries': [
                dirEntry('.git', '/root/workspace/.git'),
                dirEntry('lib', '/root/workspace/lib'),
                fileEntry('bin.dat', '/root/workspace/bin.dat', 3),
                symlinkEntry('bad.txt', '/root/workspace/bad.txt'),
              ],
              'truncated': false,
            };
          }
          if (path == '/root/workspace/lib') {
            return {
              'entries': [
                fileEntry('main.dart', '/root/workspace/lib/main.dart', 30),
              ],
              'truncated': false,
            };
          }
          throw StateError('unexpected path: $path');
        },
        readBytes: (path, {allowedRoots, maxBytes = 0}) async => files[path],
      );

      expect(tool.isMutating, isFalse);
      final out = await tool.execute(const {'pattern': 'todo'});
      expect(out, '/root/workspace/lib/main.dart:2:   // TODO fix');
    });

    test('falls back to single-file scan when directory list fails', () async {
      final tool = GrepTool(
        listDirectory: ({required path, allowedRoots, maxEntries = 200}) async {
          throw StateError('not a directory');
        },
        readBytes: (path, {allowedRoots, maxBytes = 0}) async =>
            Uint8List.fromList(utf8.encode('alpha\nbeta needle\ngamma')),
      );

      final out = await tool.execute(
        const {'pattern': 'needle', 'path': 'notes.txt'},
      );
      expect(out, '/root/workspace/notes.txt:2: beta needle');
    });

    test('reports invalid regex cleanly and blocks traversal', () async {
      final tool = GrepTool(
        listDirectory: ({required path, allowedRoots, maxEntries = 200}) async {
          fail('Should not traverse');
        },
        readBytes: (path, {allowedRoots, maxBytes = 0}) async => null,
      );

      expect(
        await tool.execute(const {'pattern': '[unclosed'}),
        contains('invalid regex'),
      );
      expect(
        await tool.execute(const {'pattern': 'x', 'path': '../../etc/passwd'}),
        contains('Path traversal'),
      );
    });
  });
}
