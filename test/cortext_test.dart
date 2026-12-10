import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cortext/cortext.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('library path candidates', () {
    test('include package native and monorepo-style engine outputs', () {
      final paths = CortextLibrary.candidateLibraryPaths(
        packageRoot: '/tmp/cortext.dart',
        engineRoot: '/tmp/cortext',
      );
      final tag = platformTag();
      final name = libraryNameForTag(tag);

      expect(
        paths.any((p) => p.replaceAll(r'\', '/').endsWith('native/$tag/$name')),
        isTrue,
        reason: 'expected package native path among $paths',
      );
      expect(
        paths.any((p) {
          final n = p.replaceAll(r'\', '/');
          return n.contains('build/ffi-release') && n.endsWith(name);
        }),
        isTrue,
      );
      expect(
        paths.any((p) {
          final n = p.replaceAll(r'\', '/');
          return n.contains('zig-out/lib') && n.endsWith(name);
        }),
        isTrue,
      );
      expect(
        paths.any((p) {
          final n = p.replaceAll(r'\', '/');
          return n.contains('cortext.cpp/build/ffi-release') &&
              n.endsWith(name);
        }),
        isTrue,
        reason: 'expected ../cortext.cpp candidate among $paths',
      );
    });

    test('platformTag is a supported release target on desktop hosts', () {
      final tag = platformTag();
      expect(supportedNativeTargets, hasLength(5));
      expect(supportedNativeTargets, isNot(contains('windows-aarch64')));
      expect(supportedNativeTargets.contains(tag), isTrue, reason: 'tag=$tag');
    });
  });

  group('native engine (integration)', () {
    Cortext? engine;

    setUpAll(() {
      // Prefer package-vendored natives, CORTEXT_ASSETS_DIR, or release download.
      engine = Cortext(dbPath: ':memory:');
    });

    tearDownAll(() {
      engine?.close();
    });

    test('version is non-empty', () {
      expect(engine!.version(), isNotEmpty);
    });

    test('processText exposes consolidation_state', () {
      final ctx = engine!.processText(
        'Dart binding consolidation-state contract probe.',
        'contract/runtime',
        const ProcessOptions(
          includeEmbedding: false,
          retention: Retention.ephemeral,
        ),
      );
      expect(ctx['consolidation_state'], isA<String>());
      expect(<String>[
        'none',
        'recommended',
        'required',
      ], contains(ctx['consolidation_state']));
    });

    test('durable process then embedText returns 512-dim embedding', () {
      engine!.processText(
        'Bailey likes tennis balls.',
        'chat/main',
        const ProcessOptions(retention: Retention.durable),
      );
      final emb = engine!.embedText('embed without storing');
      expect(emb, hasLength(512));
    });

    test('explicit v3 Config initializes engine cleanly', () {
      final configured = Cortext(
        dbPath: ':memory:',
        config: const Config(
          focus: 0.6,
          sensitivity: 0.4,
          stability: 0.7,
          affectInterrupt: false,
          signalFilterAudioEnabled: true,
          signalFilterImageEnabled: true,
          signalFilterTextEnabled: false,
        ),
      );
      addTearDown(configured.close);
      expect(configured.embedText('config probe'), hasLength(512));
    });

    test('flush and reset succeed', () {
      engine!.flush();
      engine!.reset();
    });
  });

  group('media payloads', () {
    test('accept arbitrary binary bytes with a MIME type', () {
      final media = Media(
        data: Uint8List.fromList(<int>[0, 1, 255, 0, 42]),
        mimetype: 'application/octet-stream',
      );
      expect(media.data, orderedEquals(<int>[0, 1, 255, 0, 42]));
      expect(media.mimetype, 'application/octet-stream');
    });

    test('mixed memory returns every payload with its MIME type', () {
      final dir = Directory.systemTemp.createTempSync('cortext_mixed_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final engine = Cortext(dbPath: '${dir.path}/mixed.db');
      addTearDown(engine.close);
      final photo = Uint8List.fromList(<int>[
        0xff,
        0xd8,
        0xff,
        0xe0,
        1,
        2,
        3,
        0xff,
        0xd9,
      ]);
      // One turn = one source: a text signal and its photo, as peers.
      engine.processText(
        'The parking garage ticket says level 4 spot 27.',
        'chat/user/turn1',
        const ProcessOptions(retention: Retention.natural),
      );
      engine.processImageWithMedia(
        Uint8List(8 * 8 * 3)..fillRange(0, 8 * 8 * 3, 128),
        8,
        8,
        3,
        'chat/user/turn1',
        Media(data: photo, mimetype: 'image/jpeg'),
        const ProcessOptions(retention: Retention.durable),
      );
      final ctx = engine.processText(
        'parking garage level spot',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final memories = <Map<String, dynamic>>[
        for (final m in [
          ...ctx['retrieved_memory'] as List,
          ...ctx['working_memory'] as List,
        ])
          Map<String, dynamic>.from(m as Map),
      ];
      final mixed = memories.where((m) => m['modality'] == 'mixed').toList();
      expect(mixed, isNotEmpty);
      for (final memory in mixed) {
        final content = [
          for (final c in memory['content'] as List)
            Map<String, dynamic>.from(c as Map),
        ];
        expect(
          content.map((c) => c['mimetype']),
          unorderedEquals(<String>['text/plain', 'image/jpeg']),
        );
        final image = content.firstWhere((c) => c['mimetype'] == 'image/jpeg');
        expect(base64Decode(image['base64'] as String), orderedEquals(photo));
      }
    });

    test('an evidence budget bounds standing and retrieved memory', () {
      final dir = Directory.systemTemp.createTempSync('cortext_budget_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final engine = Cortext(dbPath: '${dir.path}/budget.db');
      addTearDown(engine.close);
      const durable = ProcessOptions(retention: Retention.durable);
      engine.processText(
        'Always answer with the departure pier.',
        'chat/rules',
        durable,
      );
      for (var i = 0; i < 6; i++) {
        engine.processText(
          'The ferry to the island leaves at ${6 + i} from pier four.',
          'chat/ferry/$i',
          durable,
        );
      }
      int evidence(Map<String, dynamic> ctx) {
        var bytes = 0;
        for (final key in ['standing_memory', 'retrieved_memory']) {
          for (final m in ctx[key] as List) {
            for (final c in (m as Map)['content'] as List) {
              final content = c as Map;
              bytes += (content['mimetype'] as String).startsWith('text/')
                  ? content['size_bytes'] as int
                  : 480;
            }
          }
        }
        return bytes;
      }

      const query = 'When does the ferry leave?';
      final whole = engine.processText(
        query,
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final wholeCount = (whole['retrieved_memory'] as List).length;
      expect(wholeCount, greaterThanOrEqualTo(2));
      final budget = evidence(whole) ~/ 2;
      final budgeted = engine.processText(
        query,
        'query/public',
        ProcessOptions(
          retention: Retention.ephemeral,
          evidenceBudgetBytes: budget,
        ),
      );
      expect(evidence(budgeted), lessThanOrEqualTo(budget));
      expect(
        (budgeted['retrieved_memory'] as List).length,
        lessThan(wholeCount),
      );
      expect(
        () => engine.processText(
          query,
          'query/public',
          const ProcessOptions(evidenceBudgetBytes: 0),
        ),
        throwsArgumentError,
      );
    });

    test('rejects media data without a MIME type before native', () {
      final engine = Cortext(dbPath: ':memory:');
      addTearDown(engine.close);
      expect(
        () => engine.processTextWithMediaJson(
          'text with invalid media',
          'media/validation',
          Media(data: Uint8List.fromList(<int>[1]), mimetype: ''),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('image validation', () {
    test('rejects undersized buffers before native', () {
      final engine = Cortext(dbPath: ':memory:');
      addTearDown(engine.close);
      expect(
        () => engine.processImage(Uint8List(3), 2, 2, 3, 'img'),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('text with caller media', () {
    late Directory dir;
    late Cortext engine;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('cortext_text_media_');
      engine = Cortext(dbPath: p.join(dir.path, 'media.db'));
    });

    tearDown(() {
      engine.close();
      dir.deleteSync(recursive: true);
    });

    test('stores binary media in place of the text and recalls it', () {
      final png = Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4e,
        0x47,
        0x0d,
        0x0a,
        0x1a,
        0x0a,
        0,
        1,
        2,
        255,
      ]);
      engine.processTextWithMedia(
        'Receipt for the blue enamel kettle bought at the harbour market.',
        'chat/receipts',
        Media(data: png, mimetype: 'image/png'),
        const ProcessOptions(retention: Retention.durable),
      );
      final ctx = engine.processText(
        'blue enamel kettle receipt harbour market',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final memory = _allMemories(ctx).firstWhere(
        (m) => _contents(m).any((c) => c['mimetype'] == 'image/png'),
        orElse: () => fail('no memory carried the image/png payload: $ctx'),
      );
      expect(memory['mimetype'], 'image/png');
      final content = _contents(
        memory,
      ).firstWhere((c) => c['mimetype'] == 'image/png');
      expect(base64Decode(content['base64'] as String), orderedEquals(png));
    });

    test('text/* media is stored as the text payload', () {
      const markdown = '# Kettle\n\nBlue enamel, harbour market, 12 euro.';
      engine.processTextWithMedia(
        'Kettle note: blue enamel from the harbour market.',
        'chat/notes',
        Media(
          data: Uint8List.fromList(utf8.encode(markdown)),
          mimetype: 'text/markdown',
        ),
        const ProcessOptions(retention: Retention.durable),
      );
      final ctx = engine.processText(
        'blue enamel kettle harbour market note',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final content = _allMemories(ctx)
          .expand(_contents)
          .firstWhere(
            (c) => c['mimetype'] == 'text/markdown',
            orElse: () => fail('no text/markdown payload recalled: $ctx'),
          );
      expect(utf8.decode(base64Decode(content['base64'] as String)), markdown);
    });

    test('null or empty media stores the canonical text', () {
      const text = 'The lighthouse keeper feeds the gulls at dawn.';
      engine.processTextWithMedia(
        text,
        'chat/lighthouse',
        null,
        const ProcessOptions(retention: Retention.durable),
      );
      const emptyMediaText = 'The lighthouse lamp is serviced every spring.';
      engine.processTextWithMedia(
        emptyMediaText,
        'chat/lighthouse-2',
        Media(data: Uint8List(0), mimetype: 'image/png'),
        const ProcessOptions(retention: Retention.durable),
      );
      final ctx = engine.processText(
        'lighthouse keeper gulls lamp',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final contents = _allMemories(ctx).expand(_contents).toList();
      expect(contents, isNotEmpty);
      for (final c in contents) {
        expect(c['mimetype'], 'text/plain');
      }
      expect(
        contents.map((c) => utf8.decode(base64Decode(c['base64'] as String))),
        containsAll(<String>[text, emptyMediaText]),
      );
    });

    test('a query with media honours the evidence budget', () {
      final jpeg = Uint8List.fromList(<int>[0xff, 0xd8, 0xff, 0xe0, 9, 0xff]);
      for (var i = 0; i < 4; i++) {
        engine.processTextWithMedia(
          'Photo $i of the tide pool by the north jetty.',
          'chat/tide/$i',
          Media(data: jpeg, mimetype: 'image/jpeg'),
          const ProcessOptions(retention: Retention.durable),
        );
      }
      final whole = engine.processTextWithMedia(
        'tide pool north jetty photo',
        'query/public',
        null,
        const ProcessOptions(retention: Retention.ephemeral),
      );
      expect(whole['retrieved_memory'], isNotEmpty);
      expect(_evidenceBytes(whole), greaterThan(2 * mediaEvidenceBytes));
      const budget = 2 * mediaEvidenceBytes;
      final ctx = engine.processTextWithMedia(
        'tide pool north jetty photo',
        'query/public',
        null,
        const ProcessOptions(
          retention: Retention.ephemeral,
          evidenceBudgetBytes: budget,
        ),
      );
      expect(_evidenceBytes(ctx), lessThanOrEqualTo(budget));
      expect(ctx['retrieved_memory'], isNotEmpty);
    });
  });

  group('standing memory', () {
    test('a query returns directives in their own block; writes do not', () {
      final dir = Directory.systemTemp.createTempSync('cortext_standing_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final engine = Cortext(dbPath: p.join(dir.path, 'standing.db'));
      addTearDown(engine.close);
      const durable = ProcessOptions(retention: Retention.durable);
      const directive =
          'From now on, always reply in British English and keep answers concise.';
      final write = engine.processText(directive, 'chat/rules', durable);
      expect(write['standing_memory'], isEmpty);
      engine.processText(
        'The bakery on Mill Lane opens at seven.',
        'chat/bakery',
        durable,
      );
      final ctx = engine.processText(
        'When does the bakery open?',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final standing = [
        for (final m in ctx['standing_memory'] as List)
          Map<String, dynamic>.from(m as Map),
      ];
      expect(standing, isNotEmpty);
      expect(
        standing
            .expand(_contents)
            .map((c) => utf8.decode(base64Decode(c['base64'] as String))),
        contains(directive),
      );
      expect(ctx['retrieved_memory'], isA<List>());
    });
  });

  group('whole memories', () {
    test('long memories are not trimmed without an evidence budget', () {
      final dir = Directory.systemTemp.createTempSync('cortext_whole_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final engine = Cortext(dbPath: p.join(dir.path, 'whole.db'));
      addTearDown(engine.close);
      final buffer = StringBuffer('Packing list for the glacier trek: ');
      for (var i = 0; buffer.length < 5000; i++) {
        buffer.write('item $i is a spare pair of wool socks, ');
      }
      final text = buffer.toString();
      engine.processText(
        text,
        'chat/packing',
        const ProcessOptions(retention: Retention.durable),
      );
      final ctx = engine.processText(
        'glacier trek packing list wool socks',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final content = _allMemories(ctx)
          .where((m) => m['source_id'] == 'chat/packing')
          .expand(_contents)
          .toList();
      expect(content, isNotEmpty);
      expect(
        content.map((c) => utf8.decode(base64Decode(c['base64'] as String))),
        contains(text),
      );
    });
  });

  group('per-content timestamps', () {
    test('every content blob carries its stored signal time in ms', () {
      final dir = Directory.systemTemp.createTempSync('cortext_ts_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final engine = Cortext(dbPath: p.join(dir.path, 'ts.db'));
      addTearDown(engine.close);
      final before = DateTime.now().millisecondsSinceEpoch;
      engine.processText(
        'The allotment shed key hangs behind the blue door.',
        'chat/shed',
        const ProcessOptions(retention: Retention.durable),
      );
      final after = DateTime.now().millisecondsSinceEpoch;
      final ctx = engine.processText(
        'Where is the allotment shed key?',
        'query/public',
        const ProcessOptions(retention: Retention.ephemeral),
      );
      final contents = _allMemories(
        ctx,
      ).where((m) => m['source_id'] == 'chat/shed').expand(_contents).toList();
      expect(contents, isNotEmpty);
      for (final c in contents) {
        expect(c['timestamp'], isA<int>());
        expect(c['timestamp'], inInclusiveRange(before, after));
      }
    });
  });

  group('reference-time retrieval', () {
    late Directory dir;
    late Cortext engine;
    const query = 'Which platform does the night train leave from?';

    setUp(() {
      dir = Directory.systemTemp.createTempSync('cortext_reftime_');
      engine = Cortext(dbPath: p.join(dir.path, 'reftime.db'));
      for (var i = 0; i < 3; i++) {
        engine.processText(
          'The night train to the coast leaves from platform ${4 + i}.',
          'chat/train/$i',
          const ProcessOptions(retention: Retention.durable),
        );
      }
    });

    tearDown(() {
      engine.close();
      dir.deleteSync(recursive: true);
    });

    // Long-term recall (standing + retrieved); working memory is the live
    // conversation and is not filtered by a reference time.
    Set<Object?> recalledTrainSources(ProcessOptions options) {
      final ctx = engine.processText(query, 'query/public', options);
      return {
        for (final key in ['standing_memory', 'retrieved_memory'])
          for (final m in ctx[key] as List)
            if (((m as Map)['source_id'] as String).startsWith('chat/train/'))
              m['source_id'],
      };
    }

    List<Object?> retrieved(ProcessOptions options) =>
        engine.processText(query, 'query/public', options)['retrieved_memory']
            as List;

    test('without asOf keeps retrieval of memories stored after T', () {
      final past = DateTime.utc(2001, 1, 1);
      expect(
        retrieved(const ProcessOptions(retention: Retention.ephemeral)),
        isNotEmpty,
      );
      expect(
        retrieved(
          ProcessOptions(retention: Retention.ephemeral, referenceTime: past),
        ),
        isNotEmpty,
      );
    });

    test('asOf hides memories stored after the reference time', () {
      final past = DateTime.utc(2001, 1, 1);
      expect(
        recalledTrainSources(
          ProcessOptions(
            retention: Retention.ephemeral,
            referenceTime: past,
            asOf: true,
          ),
        ),
        isEmpty,
      );
      final future = DateTime.now().add(const Duration(hours: 1));
      expect(
        retrieved(
          ProcessOptions(
            retention: Retention.ephemeral,
            referenceTime: future,
            asOf: true,
          ),
        ),
        isNotEmpty,
      );
    });

    test('rejects asOf without a reference time and non-query calls', () {
      expect(
        () => engine.processText(
          query,
          'query/public',
          const ProcessOptions(retention: Retention.ephemeral, asOf: true),
        ),
        throwsArgumentError,
      );
      expect(
        () => engine.processText(
          query,
          'query/public',
          ProcessOptions(
            retention: Retention.durable,
            referenceTime: DateTime.utc(2001),
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => engine.processText(
          query,
          'query/public',
          ProcessOptions(
            retention: Retention.ephemeral,
            referenceTime: DateTime.utc(1970),
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('EmbeddingGemma-2 model resolution and shard reassembly', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('cortext_gemma2_');
    });

    tearDown(() => dir.deleteSync(recursive: true));

    File writeBytes(String path, List<int> bytes) {
      final file = File(path)..createSync(recursive: true);
      file.writeAsBytesSync(bytes);
      return file;
    }

    File writeSyntheticModel(String path, {int bytes = 1024 * 1024}) =>
        writeBytes(path, Uint8List(bytes));

    Directory buildSyntheticAssetsTree({
      required List<List<int>> modelChunks,
      required List<List<int>> mmprojChunks,
      String schema = modelsManifestSchema,
      String? overrideChunkSha,
      int? overrideChunkSize,
      String? overrideModelSha,
      String? overrideModelFilename,
    }) {
      final root = Directory(p.join(dir.path, 'assets'))
        ..createSync(recursive: true);
      final modelsDir = Directory(p.join(root.path, 'models'))
        ..createSync(recursive: true);

      Map<String, Object?> writeAsset({
        required String filename,
        required String role,
        required List<String> requiredFor,
        required List<List<int>> chunks,
        String? chunkShaOverride,
        int? chunkSizeOverride,
        String? totalShaOverride,
      }) {
        final full = BytesBuilder();
        final chunkEntries = <Map<String, Object?>>[];
        final baseName = p.basename(filename);
        for (var i = 0; i < chunks.length; i++) {
          final data = chunks[i];
          full.add(data);
          final suffix = i.toString().padLeft(3, '0');
          final relChunk = '$gemma2ModelDirName/chunks/$baseName.part-$suffix';
          writeBytes(
            p.joinAll(<String>[modelsDir.path, ...relChunk.split('/')]),
            data,
          );
          chunkEntries.add(<String, Object?>{
            'filename': relChunk,
            'size': i == 0 && chunkSizeOverride != null
                ? chunkSizeOverride
                : data.length,
            'sha256': i == 0 && chunkShaOverride != null
                ? chunkShaOverride
                : sha256.convert(data).toString(),
          });
        }
        final assembled = full.takeBytes();
        return <String, Object?>{
          'filename': filename,
          'role': role,
          'required_for': requiredFor,
          'size': assembled.length,
          'sha256': totalShaOverride ?? sha256.convert(assembled).toString(),
          'chunks': chunkEntries,
        };
      }

      final manifest = <String, Object?>{
        'schema': schema,
        'cortext_version': '3.0.0',
        'model_family': 'embeddinggemma-2',
        'chunk_size_bytes': 50331648,
        'assets': <Map<String, Object?>>[
          writeAsset(
            filename: overrideModelFilename ?? gemma2ModelRelativePath,
            role: 'text_backbone',
            requiredFor: const <String>['text', 'image', 'audio'],
            chunks: modelChunks,
            chunkShaOverride: overrideChunkSha,
            chunkSizeOverride: overrideChunkSize,
            totalShaOverride: overrideModelSha,
          ),
          writeAsset(
            filename: gemma2MmprojRelativePath,
            role: 'multimodal_projector',
            requiredFor: const <String>['image', 'audio'],
            chunks: mmprojChunks,
          ),
        ],
      };
      File(
        p.join(modelsDir.path, 'manifest.json'),
      ).writeAsStringSync(jsonEncode(manifest));
      return root;
    }

    test('CORTEXT_GEMMA2_MODEL_PATH wins when it exists', () {
      final model = writeBytes(p.join(dir.path, 'custom', 'model.gguf'), [
        1,
        2,
        3,
        4,
      ]);
      expect(
        findGemma2ModelPath(environment: {gemma2ModelPathEnv: model.path}),
        model.absolute.path,
      );
    });

    test('a missing CORTEXT_GEMMA2_MODEL_PATH resolves to null', () {
      writeSyntheticModel(p.join(dir.path, gemma2ModelFileName));
      expect(
        findGemma2ModelPath(
          environment: {
            gemma2ModelPathEnv: p.join(dir.path, 'missing.gguf'),
            modelDirEnv: dir.path,
          },
        ),
        isNull,
      );
    });

    test('resolves model and mmproj from CORTEXT_MODEL_DIR', () {
      final model = writeSyntheticModel(
        p.join(dir.path, 'models_flat', gemma2ModelFileName),
      );
      final mmproj = writeSyntheticModel(
        p.join(dir.path, 'models_flat', gemma2MmprojFileName),
      );
      final env = {modelDirEnv: p.join(dir.path, 'models_flat')};
      expect(findGemma2ModelPath(environment: env), model.absolute.path);
      expect(findGemma2MmprojPath(environment: env), mmproj.absolute.path);
    });

    test(
      'CORTEXT_GEMMA2_MMPROJ_PATH wins when present and returns null when missing',
      () {
        final mmproj = writeBytes(p.join(dir.path, 'custom', 'mmproj.gguf'), [
          5,
          6,
          7,
        ]);
        expect(
          findGemma2MmprojPath(environment: {gemma2MmprojPathEnv: mmproj.path}),
          mmproj.absolute.path,
        );
        writeSyntheticModel(
          p.join(dir.path, 'models', gemma2ModelDirName, gemma2MmprojFileName),
        );
        expect(
          findGemma2MmprojPath(
            environment: {
              gemma2MmprojPathEnv: p.join(dir.path, 'missing-mmproj.gguf'),
              'CORTEXT_ASSETS_DIR': dir.path,
            },
          ),
          isNull,
        );
      },
    );

    test('resolves sibling mmproj beside modelPath and from assets tree', () {
      final model = writeSyntheticModel(
        p.join(dir.path, 'gguf', gemma2ModelFileName),
      );
      final siblingMmproj = writeSyntheticModel(
        p.join(dir.path, 'gguf', gemma2MmprojFileName),
      );
      expect(
        findGemma2MmprojPath(modelPath: model.path, environment: const {}),
        siblingMmproj.absolute.path,
      );

      final assetsModel = writeSyntheticModel(
        p.join(
          dir.path,
          'tree',
          'models',
          gemma2ModelDirName,
          gemma2ModelFileName,
        ),
      );
      final assetsMmproj = writeSyntheticModel(
        p.join(
          dir.path,
          'tree',
          'models',
          gemma2ModelDirName,
          gemma2MmprojFileName,
        ),
      );
      final assetsEnv = {'CORTEXT_ASSETS_DIR': p.join(dir.path, 'tree')};
      expect(
        findGemma2ModelPath(environment: assetsEnv),
        assetsModel.absolute.path,
      );
      expect(
        findGemma2MmprojPath(environment: assetsEnv),
        assetsMmproj.absolute.path,
      );
    });

    test(
      'materializeModels reassembles chunks, verifies checksums, and caches',
      () {
        final modelChunks = <List<int>>[
          utf8.encode('gemma2-header-'),
          utf8.encode('chunk-one-'),
          utf8.encode('chunk-two'),
        ];
        final mmprojChunks = <List<int>>[
          utf8.encode('mmproj-part-0-'),
          utf8.encode('mmproj-part-1'),
        ];
        final root = buildSyntheticAssetsTree(
          modelChunks: modelChunks,
          mmprojChunks: mmprojChunks,
        );
        final outDir = Directory(p.join(dir.path, 'out'))..createSync();

        final result = materializeModels(
          assetsRoot: root.path,
          outputDir: outDir.path,
        );

        expect(File(result.modelPath).existsSync(), isTrue);
        expect(result.mmprojPath, isNotNull);
        expect(File(result.mmprojPath!).existsSync(), isTrue);
        expect(
          File(result.modelPath).readAsStringSync(),
          'gemma2-header-chunk-one-chunk-two',
        );
        expect(
          File(result.mmprojPath!).readAsStringSync(),
          'mmproj-part-0-mmproj-part-1',
        );
        // No leftover .tmp files in output directory.
        final modelDirEntries = Directory(
          p.dirname(result.modelPath),
        ).listSync().map((e) => p.basename(e.path)).toList();
        expect(modelDirEntries.where((n) => n.contains('.tmp.')), isEmpty);

        // Re-calling with verifyExisting succeeds and reuses assembled files.
        final second = materializeModels(
          assetsRoot: root.path,
          outputDir: outDir.path,
          verifyExisting: true,
        );
        expect(second.modelPath, result.modelPath);
        expect(second.mmprojPath, result.mmprojPath);
      },
    );

    test(
      'materializeModels rejects corrupt chunk sha256 without leaving files',
      () {
        final root = buildSyntheticAssetsTree(
          modelChunks: [utf8.encode('part-a'), utf8.encode('part-b')],
          mmprojChunks: [utf8.encode('mm')],
          overrideChunkSha: '0' * 64,
        );
        final outDir = Directory(p.join(dir.path, 'out-bad-sha'))..createSync();

        expect(
          () =>
              materializeModels(assetsRoot: root.path, outputDir: outDir.path),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('chunk sha256 mismatch'),
            ),
          ),
        );
        expect(
          File(
            p.joinAll(<String>[
              outDir.path,
              ...gemma2ModelRelativePath.split('/'),
            ]),
          ).existsSync(),
          isFalse,
        );
      },
    );

    test('materializeModels rejects chunk size mismatch', () {
      final root = buildSyntheticAssetsTree(
        modelChunks: [utf8.encode('part-a')],
        mmprojChunks: [utf8.encode('mm')],
        overrideChunkSize: 999,
      );
      final outDir = Directory(p.join(dir.path, 'out-bad-size'))..createSync();

      expect(
        () => materializeModels(assetsRoot: root.path, outputDir: outDir.path),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('chunk size mismatch'),
          ),
        ),
      );
    });

    test(
      'materializeModels rejects assembled sha256 mismatch and bad schema',
      () {
        final badTotalRoot = buildSyntheticAssetsTree(
          modelChunks: [utf8.encode('part-a')],
          mmprojChunks: [utf8.encode('mm')],
          overrideModelSha: 'f' * 64,
        );
        expect(
          () => materializeModels(
            assetsRoot: badTotalRoot.path,
            outputDir: p.join(dir.path, 'out-bad-total'),
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('assembled model sha256 mismatch'),
            ),
          ),
        );

        final badSchemaRoot = buildSyntheticAssetsTree(
          modelChunks: [utf8.encode('part-a')],
          mmprojChunks: [utf8.encode('mm')],
          schema: 'augmem.cortext.models.v1',
        );
        expect(
          () => materializeModels(
            assetsRoot: badSchemaRoot.path,
            outputDir: p.join(dir.path, 'out-bad-schema'),
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('unsupported models manifest schema'),
            ),
          ),
        );
      },
    );

    test('materializeModels rejects path traversal filenames', () {
      final root = buildSyntheticAssetsTree(
        modelChunks: [utf8.encode('part-a')],
        mmprojChunks: [utf8.encode('mm')],
        overrideModelFilename: '../escape.gguf',
      );
      expect(
        () => materializeModels(
          assetsRoot: root.path,
          outputDir: p.join(dir.path, 'out-escape'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('unsafe relative path'),
          ),
        ),
      );
    });

    test(
      'a missing pinned CORTEXT_GEMMA2_MODEL_PATH fails engine creation',
      () async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          ['run', p.join('test', 'support', 'create_engine.dart')],
          environment: {
            gemma2ModelPathEnv: p.join(
              dir.path,
              'missing',
              gemma2ModelFileName,
            ),
          },
        );
        expect(result.exitCode, 3, reason: '${result.stdout}${result.stderr}');
        expect(
          result.stderr,
          contains('CORTEXT_GEMMA2_MODEL_PATH points to a missing file'),
        );
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'a missing pinned CORTEXT_GEMMA2_MMPROJ_PATH fails engine creation',
      () async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          ['run', p.join('test', 'support', 'create_engine.dart')],
          environment: {
            gemma2MmprojPathEnv: p.join(
              dir.path,
              'missing',
              gemma2MmprojFileName,
            ),
          },
        );
        expect(result.exitCode, 3, reason: '${result.stdout}${result.stderr}');
        expect(
          result.stderr,
          contains('CORTEXT_GEMMA2_MMPROJ_PATH points to a missing file'),
        );
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'the test environment resolves EmbeddingGemma-2 and embeds at 512d',
      () {
        final model = findGemma2ModelPath();
        final mmproj = findGemma2MmprojPath(modelPath: model);
        if (model != null) {
          expect(
            mmproj,
            isNotNull,
            reason: 'model at $model should have sibling $gemma2MmprojFileName',
          );
        }
        final engine = Cortext(dbPath: ':memory:');
        addTearDown(engine.close);
        expect(engine.embedText('gemma2 smoke'), hasLength(512));
      },
    );
  });
}

List<Map<String, dynamic>> _allMemories(Map<String, dynamic> ctx) => [
  for (final key in ['standing_memory', 'retrieved_memory', 'working_memory'])
    for (final m in (ctx[key] as List?) ?? const [])
      Map<String, dynamic>.from(m as Map),
];

List<Map<String, dynamic>> _contents(Map<String, dynamic> memory) => [
  for (final c in memory['content'] as List)
    Map<String, dynamic>.from(c as Map),
];

int _evidenceBytes(Map<String, dynamic> ctx) {
  var bytes = 0;
  for (final key in ['standing_memory', 'retrieved_memory']) {
    for (final m in ctx[key] as List) {
      for (final c in _contents(Map<String, dynamic>.from(m as Map))) {
        bytes += (c['mimetype'] as String).startsWith('text/')
            ? c['size_bytes'] as int
            : mediaEvidenceBytes;
      }
    }
  }
  return bytes;
}
