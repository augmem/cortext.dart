import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'assets.dart';

/// Environment variable pinning an explicit EmbeddingGemma-2 GGUF file path.
const gemma2ModelPathEnv = 'CORTEXT_GEMMA2_MODEL_PATH';

/// Environment variable pinning an explicit multimodal projector GGUF path.
const gemma2MmprojPathEnv = 'CORTEXT_GEMMA2_MMPROJ_PATH';

/// Environment variable pointing to a directory containing EmbeddingGemma-2
/// GGUF files (directly or under `embeddinggemma-2-GGUF/`).
const modelDirEnv = 'CORTEXT_MODEL_DIR';

/// Optional environment variable overriding where reassembled GGUF models are
/// written when materializing from release shards.
const modelCacheDirEnv = 'CORTEXT_MODEL_CACHE_DIR';

/// Expected schema identifier in `models/manifest.json`.
const modelsManifestSchema = 'augmem.cortext.models.v2';

/// Subdirectory holding EmbeddingGemma-2 GGUF weights under `models/`.
const gemma2ModelDirName = 'embeddinggemma-2-GGUF';

/// Default EmbeddingGemma-2 text backbone GGUF file name.
const gemma2ModelFileName = 'embeddinggemma-2-Q8_0.gguf';

/// Default EmbeddingGemma-2 multimodal projector GGUF file name.
const gemma2MmprojFileName = 'mmproj-embeddinggemma-2-Q8_0.gguf';

/// Relative path of the text backbone GGUF inside `models/`.
const gemma2ModelRelativePath = '$gemma2ModelDirName/$gemma2ModelFileName';

/// Relative path of the multimodal projector GGUF inside `models/`.
const gemma2MmprojRelativePath = '$gemma2ModelDirName/$gemma2MmprojFileName';

const _gemma2ModelCandidates = <String>[
  'embeddinggemma-2-Q8_0.gguf',
  'embeddinggemma-2-BF16.gguf',
  'embeddinggemma-2-F16.gguf',
  'embeddinggemma-2.gguf',
];

const _gemma2MmprojCandidates = <String>[
  'mmproj-embeddinggemma-2-Q8_0.gguf',
  'mmproj-embeddinggemma-2-BF16.gguf',
  'mmproj-embeddinggemma-2-F16.gguf',
  'mmproj-embeddinggemma-2.gguf',
];

// Smallest file accepted during heuristic on-disk discovery, so Git LFS
// pointers and truncated downloads are skipped.
const _minModelBytes = 1024 * 1024;
const _streamBufferBytes = 1024 * 1024;

typedef _SetenvNative =
    Int32 Function(Pointer<Utf8> name, Pointer<Utf8> value, Int32 overwrite);
typedef _SetenvDart =
    int Function(Pointer<Utf8> name, Pointer<Utf8> value, int overwrite);

typedef _UnsetenvNative = Int32 Function(Pointer<Utf8> name);
typedef _UnsetenvDart = int Function(Pointer<Utf8> name);

typedef _PutenvSNative =
    Int32 Function(Pointer<Utf8> name, Pointer<Utf8> value);
typedef _PutenvSDart = int Function(Pointer<Utf8> name, Pointer<Utf8> value);

typedef _PutenvNative = Int32 Function(Pointer<Utf8> entry);
typedef _PutenvDart = int Function(Pointer<Utf8> entry);

_SetenvDart? _setenv;
_UnsetenvDart? _unsetenv;
_PutenvSDart? _putenvS;
_PutenvDart? _putenv;
bool _envFnsResolved = false;

void _resolveEnvFns() {
  if (_envFnsResolved) {
    return;
  }
  _envFnsResolved = true;
  if (Platform.isWindows) {
    // On Windows, cortext.dll reads environment variables through the C
    // runtime's getenv, which observes updates made via UCRT/MSVCRT _putenv_s
    // (or _putenv). Probe the standard CRT DLLs matching cortext.go.
    for (final dll in const <String>[
      'ucrtbase.dll',
      'msvcrt.dll',
      'api-ms-win-crt-environment-l1-1-0.dll',
    ]) {
      try {
        final lib = DynamicLibrary.open(dll);
        try {
          _putenvS = lib.lookupFunction<_PutenvSNative, _PutenvSDart>(
            '_putenv_s',
          );
        } on Object {
          _putenvS = null;
        }
        try {
          _putenv = lib.lookupFunction<_PutenvNative, _PutenvDart>('_putenv');
        } on Object {
          _putenv = null;
        }
        if (_putenvS != null || _putenv != null) {
          return;
        }
      } on Object {
        continue;
      }
    }
    return;
  }
  try {
    final lib = DynamicLibrary.process();
    _setenv = lib.lookupFunction<_SetenvNative, _SetenvDart>('setenv');
    _unsetenv = lib.lookupFunction<_UnsetenvNative, _UnsetenvDart>('unsetenv');
  } on Object {
    _setenv = null;
    _unsetenv = null;
  }
}

/// Mutates the native C runtime process environment so `cortext_create_*`
/// observes the value via `getenv`.
bool setProcessEnv(String name, String value) {
  _resolveEnvFns();
  if (Platform.isWindows) {
    final putenvS = _putenvS;
    if (putenvS != null) {
      final namePtr = name.toNativeUtf8();
      final valuePtr = value.toNativeUtf8();
      try {
        return putenvS(namePtr, valuePtr) == 0;
      } finally {
        malloc.free(namePtr);
        malloc.free(valuePtr);
      }
    }
    final putenv = _putenv;
    if (putenv != null) {
      final entryPtr = '$name=$value'.toNativeUtf8();
      try {
        return putenv(entryPtr) == 0;
      } finally {
        malloc.free(entryPtr);
      }
    }
    return false;
  }
  final setenv = _setenv;
  if (setenv == null) {
    return false;
  }
  final namePtr = name.toNativeUtf8();
  final valuePtr = value.toNativeUtf8();
  try {
    return setenv(namePtr, valuePtr, 1) == 0;
  } finally {
    malloc.free(namePtr);
    malloc.free(valuePtr);
  }
}

/// Removes [name] from the native C runtime process environment.
bool unsetProcessEnv(String name) {
  _resolveEnvFns();
  if (Platform.isWindows) {
    final putenvS = _putenvS;
    if (putenvS != null) {
      final namePtr = name.toNativeUtf8();
      final emptyPtr = ''.toNativeUtf8();
      try {
        return putenvS(namePtr, emptyPtr) == 0;
      } finally {
        malloc.free(namePtr);
        malloc.free(emptyPtr);
      }
    }
    final putenv = _putenv;
    if (putenv != null) {
      final entryPtr = '$name='.toNativeUtf8();
      try {
        return putenv(entryPtr) == 0;
      } finally {
        malloc.free(entryPtr);
      }
    }
    return false;
  }
  final unsetenv = _unsetenv;
  if (unsetenv == null) {
    return false;
  }
  final namePtr = name.toNativeUtf8();
  try {
    return unsetenv(namePtr) == 0;
  } finally {
    malloc.free(namePtr);
  }
}

/// Paths of EmbeddingGemma-2 models materialized from `models/manifest.json`.
@immutable
final class MaterializedModels {
  const MaterializedModels({
    required this.modelPath,
    required this.mmprojPath,
    required this.pathsByFilename,
  });

  /// Absolute path to the assembled text backbone GGUF (`text_backbone`).
  final String modelPath;

  /// Absolute path to the assembled multimodal projector GGUF
  /// (`multimodal_projector`), when present in the manifest.
  final String? mmprojPath;

  /// All materialized assets keyed by their manifest `filename`.
  final Map<String, String> pathsByFilename;
}

class _SingleDigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get digest {
    final value = _digest;
    if (value == null) {
      throw StateError('SHA-256 digest was not finalized');
    }
    return value;
  }

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

/// Computes the lowercase hex SHA-256 of [path] using constant streaming memory.
String fileSha256(String path) {
  final sink = _SingleDigestSink();
  final hasher = sha256.startChunkedConversion(sink);
  final buffer = Uint8List(_streamBufferBytes);
  final raf = File(path).openSync(mode: FileMode.read);
  try {
    while (true) {
      final read = raf.readIntoSync(buffer);
      if (read == 0) {
        break;
      }
      hasher.add(
        read == buffer.length ? buffer : Uint8List.sublistView(buffer, 0, read),
      );
    }
  } finally {
    raf.closeSync();
  }
  hasher.close();
  return sink.digest.toString().toLowerCase();
}

@immutable
final class _ManifestChunk {
  const _ManifestChunk({
    required this.filename,
    required this.size,
    required this.sha256,
  });

  final String filename;
  final int size;
  final String sha256;
}

@immutable
final class _ManifestAsset {
  const _ManifestAsset({
    required this.filename,
    required this.role,
    required this.size,
    required this.sha256,
    required this.chunks,
  });

  final String filename;
  final String role;
  final int size;
  final String sha256;
  final List<_ManifestChunk> chunks;
}

@immutable
final class _ModelsManifest {
  const _ModelsManifest({required this.version, required this.assets});

  final String version;
  final List<_ManifestAsset> assets;
}

_ModelsManifest _readModelsManifest(String assetsRoot) {
  final manifestPath = p.join(assetsRoot, 'models', 'manifest.json');
  final manifestFile = File(manifestPath);
  if (!manifestFile.existsSync()) {
    throw StateError('missing models manifest at $manifestPath');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(manifestFile.readAsStringSync());
  } on Object catch (err) {
    throw StateError('invalid JSON in $manifestPath: $err');
  }
  if (decoded is! Map) {
    throw StateError('expected JSON object in $manifestPath');
  }
  final schema = decoded['schema'];
  if (schema != modelsManifestSchema) {
    throw StateError(
      'unsupported models manifest schema in $manifestPath: '
      'got $schema, expected $modelsManifestSchema',
    );
  }
  final versionRaw = decoded['cortext_version'];
  final version = versionRaw is String && versionRaw.trim().isNotEmpty
      ? versionRaw.trim()
      : CortextAssets.assetsVersion();
  final rawAssets = decoded['assets'];
  if (rawAssets is! List || rawAssets.isEmpty) {
    throw StateError('models manifest $manifestPath has no assets');
  }

  final assets = <_ManifestAsset>[];
  for (final item in rawAssets) {
    if (item is! Map) {
      throw StateError('invalid asset entry in $manifestPath');
    }
    final filename = item['filename'];
    final role = item['role'];
    final size = item['size'];
    final sha = item['sha256'];
    final rawChunks = item['chunks'];
    if (filename is! String ||
        filename.isEmpty ||
        role is! String ||
        role.isEmpty ||
        size is! int ||
        size <= 0 ||
        sha is! String ||
        sha.length != 64) {
      throw StateError('malformed asset entry in $manifestPath: $item');
    }
    final chunks = <_ManifestChunk>[];
    if (rawChunks != null) {
      if (rawChunks is! List) {
        throw StateError(
          'malformed chunks list for $filename in $manifestPath',
        );
      }
      for (final c in rawChunks) {
        if (c is! Map) {
          throw StateError('malformed chunk entry for $filename');
        }
        final cName = c['filename'];
        final cSize = c['size'];
        final cSha = c['sha256'];
        if (cName is! String ||
            cName.isEmpty ||
            cSize is! int ||
            cSize <= 0 ||
            cSha is! String ||
            cSha.length != 64) {
          throw StateError('malformed chunk entry for $filename: $c');
        }
        chunks.add(
          _ManifestChunk(
            filename: cName,
            size: cSize,
            sha256: cSha.toLowerCase(),
          ),
        );
      }
    }
    assets.add(
      _ManifestAsset(
        filename: filename,
        role: role,
        size: size,
        sha256: sha.toLowerCase(),
        chunks: chunks,
      ),
    );
  }
  return _ModelsManifest(version: version, assets: assets);
}

String _resolveSafeSubpath(String rootDir, String relativePath) {
  if (relativePath.isEmpty) {
    throw StateError('empty relative path in models manifest');
  }
  final segments = relativePath.split('/');
  if (segments.any(
    (s) => s.isEmpty || s == '.' || s == '..' || s.contains(r'\'),
  )) {
    throw StateError('unsafe relative path in models manifest: $relativePath');
  }
  final rootAbs = p.normalize(p.absolute(rootDir));
  final candidate = p.normalize(p.joinAll(<String>[rootAbs, ...segments]));
  if (!p.isWithin(rootAbs, candidate)) {
    throw StateError('path escapes root in models manifest: $relativePath');
  }
  return candidate;
}

bool _existingAssetValid(
  String path,
  _ManifestAsset asset, {
  required bool verifyChecksum,
}) {
  final file = File(path);
  if (!file.existsSync() || file.lengthSync() != asset.size) {
    return false;
  }
  if (!verifyChecksum) {
    return true;
  }
  return fileSha256(path) == asset.sha256;
}

String _fallbackModelsCacheDir(String version) {
  return p.join(
    CortextAssets.userCacheBase(),
    'augmem',
    'cortext',
    'models',
    version,
  );
}

String _materializeSingleAsset(
  String modelsSourceDir,
  _ManifestAsset asset, {
  required String version,
  String? explicitOutputDir,
  bool verifyExisting = false,
}) {
  final envCacheDir = Platform.environment[modelCacheDirEnv]?.trim();
  final preferredOutDir =
      explicitOutputDir != null && explicitOutputDir.isNotEmpty
      ? p.normalize(p.absolute(explicitOutputDir))
      : (envCacheDir != null && envCacheDir.isNotEmpty
            ? p.normalize(p.absolute(envCacheDir))
            : p.normalize(p.absolute(modelsSourceDir)));

  // Fast-path: already assembled in preferred output directory.
  final preferredDest = _resolveSafeSubpath(preferredOutDir, asset.filename);
  if (_existingAssetValid(
    preferredDest,
    asset,
    verifyChecksum: verifyExisting,
  )) {
    return preferredDest;
  }

  // Also check source models dir and fallback user cache when no explicit
  // output directory was requested.
  if (explicitOutputDir == null) {
    final sourceExisting = _resolveSafeSubpath(modelsSourceDir, asset.filename);
    if (sourceExisting != preferredDest &&
        _existingAssetValid(
          sourceExisting,
          asset,
          verifyChecksum: verifyExisting,
        )) {
      return sourceExisting;
    }
    final fallbackDir = _fallbackModelsCacheDir(version);
    final fallbackExisting = _resolveSafeSubpath(fallbackDir, asset.filename);
    if (fallbackExisting != preferredDest &&
        _existingAssetValid(
          fallbackExisting,
          asset,
          verifyChecksum: verifyExisting,
        )) {
      return fallbackExisting;
    }
  }

  if (asset.chunks.isEmpty) {
    throw StateError(
      'model ${asset.filename} is missing and has no chunks in manifest',
    );
  }

  // Try writing into preferredOutDir; if that fails due to a read-only asset
  // mount and no explicit outputDir was requested, fall back to user cache.
  try {
    return _reassembleChunks(modelsSourceDir, asset, preferredDest);
  } on FileSystemException {
    if (explicitOutputDir != null) {
      rethrow;
    }
    final fallbackDest = _resolveSafeSubpath(
      _fallbackModelsCacheDir(version),
      asset.filename,
    );
    if (fallbackDest == preferredDest) {
      rethrow;
    }
    return _reassembleChunks(modelsSourceDir, asset, fallbackDest);
  }
}

String _reassembleChunks(
  String modelsSourceDir,
  _ManifestAsset asset,
  String destPath,
) {
  Directory(p.dirname(destPath)).createSync(recursive: true);
  final tmpPath = '$destPath.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}';
  final tmpFile = File(tmpPath);
  final totalSink = _SingleDigestSink();
  final totalHasher = sha256.startChunkedConversion(totalSink);
  final buffer = Uint8List(_streamBufferBytes);
  var totalBytes = 0;

  RandomAccessFile? outRaf;
  try {
    outRaf = tmpFile.openSync(mode: FileMode.writeOnly);

    for (final chunk in asset.chunks) {
      final chunkPath = _resolveSafeSubpath(modelsSourceDir, chunk.filename);
      final chunkFile = File(chunkPath);
      if (!chunkFile.existsSync()) {
        throw StateError('missing model chunk: $chunkPath');
      }

      final chunkSink = _SingleDigestSink();
      final chunkHasher = sha256.startChunkedConversion(chunkSink);
      var chunkBytes = 0;

      final inRaf = chunkFile.openSync(mode: FileMode.read);
      try {
        while (true) {
          final read = inRaf.readIntoSync(buffer);
          if (read == 0) {
            break;
          }
          final view = read == buffer.length
              ? buffer
              : Uint8List.sublistView(buffer, 0, read);
          chunkHasher.add(view);
          totalHasher.add(view);
          outRaf.writeFromSync(view);
          chunkBytes += read;
          totalBytes += read;
        }
      } finally {
        inRaf.closeSync();
      }

      chunkHasher.close();
      if (chunkBytes != chunk.size) {
        throw StateError(
          'model chunk size mismatch for ${chunk.filename}: '
          'got $chunkBytes want ${chunk.size}',
        );
      }
      final gotChunkSha = chunkSink.digest.toString().toLowerCase();
      if (gotChunkSha != chunk.sha256) {
        throw StateError(
          'model chunk sha256 mismatch for ${chunk.filename}: '
          'got $gotChunkSha want ${chunk.sha256}',
        );
      }
    }

    outRaf.flushSync();
    outRaf.closeSync();
    outRaf = null;

    totalHasher.close();
    if (totalBytes != asset.size) {
      throw StateError(
        'assembled model size mismatch for ${asset.filename}: '
        'got $totalBytes want ${asset.size}',
      );
    }
    final gotTotalSha = totalSink.digest.toString().toLowerCase();
    if (gotTotalSha != asset.sha256) {
      throw StateError(
        'assembled model sha256 mismatch for ${asset.filename}: '
        'got $gotTotalSha want ${asset.sha256}',
      );
    }

    tmpFile.renameSync(destPath);
    return File(destPath).absolute.path;
  } on Object {
    try {
      outRaf?.closeSync();
    } on Object {
      // best effort
    }
    try {
      if (tmpFile.existsSync()) {
        tmpFile.deleteSync();
      }
    } on Object {
      // best effort
    }
    rethrow;
  }
}

/// Reassembles a single model named [filename] from `models/manifest.json`
/// under [assetsRoot] using streaming chunk-by-chunk SHA-256 and size
/// verification and atomic rename into [outputDir] (defaulting to
/// `<assetsRoot>/models`, `CORTEXT_MODEL_CACHE_DIR`, or the user cache if
/// `<assetsRoot>/models` is read-only).
String materializeModel({
  required String filename,
  String? assetsRoot,
  String? outputDir,
  bool verifyExisting = false,
}) {
  final root = p.normalize(p.absolute(assetsRoot ?? CortextAssets.ensure()));
  final manifest = _readModelsManifest(root);
  final asset = manifest.assets.cast<_ManifestAsset?>().firstWhere(
    (a) => a!.filename == filename,
    orElse: () => null,
  );
  if (asset == null) {
    throw StateError(
      'model $filename not found in ${p.join(root, 'models', 'manifest.json')}',
    );
  }
  return _materializeSingleAsset(
    p.join(root, 'models'),
    asset,
    version: manifest.version,
    explicitOutputDir: outputDir,
    verifyExisting: verifyExisting,
  );
}

/// Reassembles all EmbeddingGemma-2 GGUF assets described by
/// `<assetsRoot>/models/manifest.json` (`augmem.cortext.models.v2`).
///
/// Each 48 MiB shard is streamed with constant memory, verified against its
/// declared byte size and SHA-256, verified again as a complete assembled GGUF,
/// and atomically renamed into [outputDir] (defaulting to `<assetsRoot>/models`,
/// `CORTEXT_MODEL_CACHE_DIR`, or the user cache when `<assetsRoot>/models` is
/// read-only).
MaterializedModels materializeModels({
  String? assetsRoot,
  String? outputDir,
  bool verifyExisting = false,
}) {
  final root = p.normalize(p.absolute(assetsRoot ?? CortextAssets.ensure()));
  final manifest = _readModelsManifest(root);
  final modelsSourceDir = p.join(root, 'models');
  final paths = <String, String>{};
  String? modelPath;
  String? mmprojPath;

  for (final asset in manifest.assets) {
    final materialized = _materializeSingleAsset(
      modelsSourceDir,
      asset,
      version: manifest.version,
      explicitOutputDir: outputDir,
      verifyExisting: verifyExisting,
    );
    paths[asset.filename] = materialized;
    if (asset.role == 'text_backbone') {
      modelPath ??= materialized;
    } else if (asset.role == 'multimodal_projector') {
      mmprojPath ??= materialized;
    }
  }

  if (modelPath == null) {
    throw StateError(
      'models manifest under $root does not declare a text_backbone asset',
    );
  }
  return MaterializedModels(
    modelPath: modelPath,
    mmprojPath: mmprojPath,
    pathsByFilename: Map<String, String>.unmodifiable(paths),
  );
}

/// Directories searched for pre-assembled EmbeddingGemma-2 GGUF files.
List<String> _modelSearchDirs(
  Map<String, String> environment, {
  bool includeHostFallbacks = true,
}) {
  final dirs = <String>[];
  void addDir(String path) {
    final normalized = p.normalize(path);
    if (!dirs.contains(normalized)) {
      dirs.add(normalized);
    }
  }

  void addModelBase(String base) {
    addDir(p.join(base, gemma2ModelDirName));
    addDir(p.join(base, 'embeddinggemma-2'));
    addDir(base);
    addDir(p.join(base, 'models', gemma2ModelDirName));
    addDir(p.join(base, 'models', 'embeddinggemma-2'));
    addDir(p.join(base, 'models'));
  }

  final modelDir = environment[modelDirEnv]?.trim();
  if (modelDir != null && modelDir.isNotEmpty) {
    addModelBase(modelDir);
  }

  final modelCacheDir = environment[modelCacheDirEnv]?.trim();
  if (modelCacheDir != null && modelCacheDir.isNotEmpty) {
    addModelBase(modelCacheDir);
  }

  final assetsDir = environment['CORTEXT_ASSETS_DIR']?.trim();
  if (assetsDir != null && assetsDir.isNotEmpty) {
    addModelBase(assetsDir);
  }

  if (includeHostFallbacks && CortextAssets.assetsDir != null) {
    addModelBase(CortextAssets.assetsDir!);
  }

  // Fallback materialized cache directory for read-only asset trees.
  if (includeHostFallbacks) {
    final versionEnv = environment['CORTEXT_ASSETS_VERSION']?.trim();
    final version = versionEnv != null && versionEnv.isNotEmpty
        ? (versionEnv.startsWith('v') ? versionEnv.substring(1) : versionEnv)
        : CortextAssets.assetsVersion();
    addModelBase(
      p.join(
        CortextAssets.userCacheBase(environment),
        'augmem',
        'cortext',
        'models',
        version,
      ),
    );
  }

  final xdg = environment['XDG_CACHE_HOME']?.trim();
  if (xdg != null && xdg.isNotEmpty) {
    addModelBase(p.join(xdg, 'cortext', 'models'));
  }
  final home = environment['HOME']?.trim();
  if (home != null && home.isNotEmpty) {
    addModelBase(p.join(home, '.cache', 'cortext', 'models'));
  }
  if (Platform.isWindows) {
    final localApp = environment['LOCALAPPDATA']?.trim();
    if (localApp != null && localApp.isNotEmpty) {
      addModelBase(p.join(localApp, 'cortext', 'models'));
    }
  }

  if (includeHostFallbacks) {
    var current = Directory.current.absolute;
    for (var i = 0; i < 8; i++) {
      addModelBase(p.join(current.path, 'models'));
      addModelBase(p.join(current.path, 'cortext.cpp', 'models'));
      addModelBase(p.join(current.path, '..', 'cortext.cpp', 'models'));
      addModelBase(p.join(current.path, 'cortext', 'models'));
      addModelBase(p.join(current.path, '..', 'cortext', 'models'));
      final parent = current.parent;
      if (parent.path == current.path) {
        break;
      }
      current = parent;
    }
  }

  return dirs;
}

String? _firstModel(Iterable<String> candidates, int minBytes) {
  for (final path in candidates) {
    final file = File(p.normalize(path));
    if (file.existsSync() && file.lengthSync() >= minBytes) {
      return file.absolute.path;
    }
  }
  return null;
}

/// Locates an assembled EmbeddingGemma-2 text backbone `.gguf` on disk (not
/// chunks).
///
/// Order: `CORTEXT_GEMMA2_MODEL_PATH` (returns null when set but missing so
/// the engine reports that path), then `CORTEXT_MODEL_DIR`,
/// `CORTEXT_MODEL_CACHE_DIR`, `CORTEXT_ASSETS_DIR`, the resolved release
/// assets/cache roots, and sibling engine checkouts.
String? findGemma2ModelPath({Map<String, String>? environment}) {
  final customEnv = environment != null;
  final env = environment ?? Platform.environment;
  final pinned = env[gemma2ModelPathEnv]?.trim();
  if (pinned != null && pinned.isNotEmpty) {
    return File(pinned).existsSync() ? File(pinned).absolute.path : null;
  }
  final dirs = _modelSearchDirs(env, includeHostFallbacks: !customEnv);
  return _firstModel([
    for (final dir in dirs)
      for (final name in _gemma2ModelCandidates) p.join(dir, name),
  ], _minModelBytes);
}

/// Locates the EmbeddingGemma-2 multimodal projector (`mmproj-*.gguf`) on disk.
///
/// Order: `CORTEXT_GEMMA2_MMPROJ_PATH` (returns null when set but missing so
/// the engine reports that path), then beside [modelPath], then
/// `CORTEXT_MODEL_DIR`, `CORTEXT_MODEL_CACHE_DIR`, `CORTEXT_ASSETS_DIR`, and
/// the standard search roots.
String? findGemma2MmprojPath({
  String? modelPath,
  Map<String, String>? environment,
}) {
  final customEnv = environment != null;
  final env = environment ?? Platform.environment;
  final pinned = env[gemma2MmprojPathEnv]?.trim();
  if (pinned != null && pinned.isNotEmpty) {
    return File(pinned).existsSync() ? File(pinned).absolute.path : null;
  }
  final dirs = _modelSearchDirs(env, includeHostFallbacks: !customEnv);
  return _firstModel([
    if (modelPath != null)
      for (final name in _gemma2MmprojCandidates)
        p.join(p.dirname(modelPath), name),
    for (final dir in dirs)
      for (final name in _gemma2MmprojCandidates) p.join(dir, name),
  ], _minModelBytes);
}

MaterializedModels? _tryMaterializeFromAssets(Map<String, String> env) {
  final explicitAssetsDir = env['CORTEXT_ASSETS_DIR']?.trim();
  if (explicitAssetsDir != null && explicitAssetsDir.isNotEmpty) {
    final root = CortextAssets.ensure();
    return materializeModels(assetsRoot: root);
  }
  if (CortextAssets.assetsDir != null) {
    return materializeModels(assetsRoot: CortextAssets.assetsDir!);
  }
  final String root;
  try {
    root = CortextAssets.ensure();
  } on Object {
    return null;
  }
  return materializeModels(assetsRoot: root);
}

/// Points the native engine at on-disk EmbeddingGemma-2 (+ `mmproj`) GGUF
/// weights before `cortext_create_with_config`.
///
/// When `CORTEXT_GEMMA2_MODEL_PATH` is unset, resolves an assembled GGUF via
/// [findGemma2ModelPath] or materializes the release shards from
/// [CortextAssets.ensure] via [materializeModels], then pins
/// `CORTEXT_GEMMA2_MODEL_PATH` (and `CORTEXT_GEMMA2_MMPROJ_PATH` when unset).
/// Explicit caller pins are never overwritten so missing pinned paths are
/// reported directly by the engine. Returns the variable names set by this
/// call; pass them to [restoreModelEnv] in a `finally` block.
List<String> ensureModelEnvForCreate() {
  final env = Platform.environment;
  final setNames = <String>[];

  var modelPath = env[gemma2ModelPathEnv]?.trim();
  String? materializedMmproj;

  if (modelPath == null || modelPath.isEmpty) {
    modelPath = findGemma2ModelPath();
    if (modelPath == null) {
      final materialized = _tryMaterializeFromAssets(env);
      if (materialized != null) {
        modelPath = materialized.modelPath;
        materializedMmproj = materialized.mmprojPath;
      }
    }
    if (modelPath == null) {
      return setNames;
    }
    if (!setProcessEnv(gemma2ModelPathEnv, modelPath)) {
      return setNames;
    }
    setNames.add(gemma2ModelPathEnv);
  } else if (!File(modelPath).existsSync()) {
    // Explicit pin points to a missing file; let native engine report it.
    return setNames;
  }

  final pinnedMmproj = env[gemma2MmprojPathEnv]?.trim();
  if (pinnedMmproj == null || pinnedMmproj.isEmpty) {
    final mmproj =
        materializedMmproj ?? findGemma2MmprojPath(modelPath: modelPath);
    if (mmproj != null && setProcessEnv(gemma2MmprojPathEnv, mmproj)) {
      setNames.add(gemma2MmprojPathEnv);
    }
  }
  return setNames;
}

/// Clears the variables [ensureModelEnvForCreate] set.
void restoreModelEnv(List<String> setNames) {
  for (final name in setNames) {
    unsetProcessEnv(name);
  }
}
