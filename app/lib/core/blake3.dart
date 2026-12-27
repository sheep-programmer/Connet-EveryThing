// BLAKE3 哈希（默认 32 字节输出），用于在客户端为待上传文件计算校验值。
// 后端以 blake3 crate 核对哈希，因此这里的实现必须与之逐字节一致。

import 'dart:typed_data';

const List<int> _iv = [
  0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, //
  0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
];

const List<int> _permute = [
  2,
  6,
  3,
  10,
  7,
  0,
  4,
  13,
  1,
  11,
  12,
  5,
  9,
  14,
  15,
  8,
];

const int _chunkLen = 1024;
const int _blockLen = 64;
const int _chunkStart = 1;
const int _chunkEnd = 2;
const int _parent = 4;
const int _root = 8;

int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF;

void _g(List<int> s, int a, int b, int c, int d, int mx, int my) {
  s[a] = (s[a] + s[b] + mx) & 0xFFFFFFFF;
  s[d] = _rotr(s[d] ^ s[a], 16);
  s[c] = (s[c] + s[d]) & 0xFFFFFFFF;
  s[b] = _rotr(s[b] ^ s[c], 12);
  s[a] = (s[a] + s[b] + my) & 0xFFFFFFFF;
  s[d] = _rotr(s[d] ^ s[a], 8);
  s[c] = (s[c] + s[d]) & 0xFFFFFFFF;
  s[b] = _rotr(s[b] ^ s[c], 7);
}

void _round(List<int> s, List<int> m) {
  _g(s, 0, 4, 8, 12, m[0], m[1]);
  _g(s, 1, 5, 9, 13, m[2], m[3]);
  _g(s, 2, 6, 10, 14, m[4], m[5]);
  _g(s, 3, 7, 11, 15, m[6], m[7]);
  _g(s, 0, 5, 10, 15, m[8], m[9]);
  _g(s, 1, 6, 11, 12, m[10], m[11]);
  _g(s, 2, 7, 8, 13, m[12], m[13]);
  _g(s, 3, 4, 9, 14, m[14], m[15]);
}

List<int> _compress(
  List<int> cv,
  List<int> blockWords,
  int counter,
  int blockLen,
  int flags,
) {
  // 状态前 8 字为链值，后 4 字为 IV 前 4 项，最后 4 字为 counter/长度/标志。
  final s = List<int>.of(cv)
    ..addAll([_iv[0], _iv[1], _iv[2], _iv[3]])
    ..addAll([
      counter & 0xFFFFFFFF,
      (counter >> 32) & 0xFFFFFFFF,
      blockLen,
      flags,
    ]);
  final m = List<int>.of(blockWords);
  for (var i = 0; i < 7; i++) {
    _round(s, m);
    if (i < 6) {
      final permuted = List<int>.filled(16, 0);
      for (var j = 0; j < 16; j++) {
        permuted[j] = m[_permute[j]];
      }
      m.setAll(0, permuted);
    }
  }
  final out = List<int>.filled(16, 0);
  for (var i = 0; i < 8; i++) {
    out[i] = s[i] ^ s[i + 8];
    out[i + 8] = s[i + 8] ^ cv[i];
  }
  return out;
}

List<int> _wordsFromBytes(Uint8List bytes, int offset, int length) {
  final block = Uint8List(_blockLen);
  block.setRange(0, length, bytes, offset);
  final data = ByteData.sublistView(block);
  return [for (var i = 0; i < 16; i++) data.getUint32(i * 4, Endian.little)];
}

/// 单块压缩输出（用于 chunk 状态与父节点哈希）。
List<int> _cvFor(
  List<int> cv,
  Uint8List chunk,
  int offset,
  int length,
  int chunkCounter,
  int flags,
) {
  // 链值只取压缩输出的前 8 个 32 位字；后 8 字仅用于 XOF 扩展。
  final out = _compress(
    cv,
    _wordsFromBytes(chunk, offset, length),
    chunkCounter,
    length,
    flags,
  );
  return out.sublist(0, 8);
}

/// 将多个块哈希聚合成单一根哈希。
class _Output {
  _Output(this.cv, this.blockWords, this.counter, this.blockLen, this.flags);
  final List<int> cv;
  final List<int> blockWords;
  final int counter;
  final int blockLen;
  final int flags;

  /// 非根节点的链值：压缩输出前 8 个 32 位字。
  List<int> chainingValue() =>
      _compress(cv, blockWords, counter, blockLen, flags).sublist(0, 8);

  Uint8List rootOutputBytes() {
    final words = _compress(cv, blockWords, counter, blockLen, _root | flags);
    final out = Uint8List(32);
    final data = ByteData.sublistView(out);
    for (var i = 0; i < 8; i++) {
      data.setUint32(i * 4, words[i], Endian.little);
    }
    return out;
  }
}

/// 计算任意长度字节的 BLAKE3 32 字节摘要。
Uint8List blake3Hash(List<int> input) =>
    (Blake3Hasher()..update(input)).digest();

/// 增量 BLAKE3：逐段喂入、随时取摘要，因此上传不必把整个文件读进内存。
/// 输出与官方测试向量和 Rust `blake3` crate 逐字节一致。
class Blake3Hasher {
  List<int> _cv = List<int>.of(_iv);

  /// 当前 chunk 的序号（从 0 开始），同时也是它之前已完成的 chunk 数。
  int _chunk = 0;

  /// 当前 chunk 内已压缩的块数；这些块都不可能是最后一块。
  int _blocks = 0;

  /// 尚未压缩的块，一定是当前 chunk 的最后一块（可能还会被后续字节填满）。
  final Uint8List _buffer = Uint8List(_blockLen);
  int _bufferLen = 0;

  /// 已完成 chunk 的链值，按子树大小自下而上堆叠，供 [digest] 从右向左合并。
  final List<List<int>> _stack = [];

  int get _filled => _blocks * _blockLen + _bufferLen;

  void update(List<int> input) {
    final bytes = input is Uint8List ? input : Uint8List.fromList(input);
    var offset = 0;
    while (offset < bytes.length) {
      if (_filled == _chunkLen) _pushChunk();
      final want = _chunkLen - _filled;
      final remaining = bytes.length - offset;
      final take = want < remaining ? want : remaining;
      _updateChunk(bytes, offset, offset + take);
      offset += take;
    }
  }

  /// 取摘要；不消耗状态，之后仍可继续 [update]。
  Uint8List digest() {
    var output = _chunkOutput();
    for (var index = _stack.length - 1; index >= 0; index--) {
      output = _parentOutput(_stack[index], output.chainingValue());
    }
    return output.rootOutputBytes();
  }

  /// 喂入当前 chunk 的连续一段，长度不超过该 chunk 的剩余空间。
  void _updateChunk(Uint8List bytes, int start, int end) {
    var offset = start;
    if (_bufferLen > 0) {
      final want = _blockLen - _bufferLen;
      final remaining = end - offset;
      final take = want < remaining ? want : remaining;
      _buffer.setRange(_bufferLen, _bufferLen + take, bytes, offset);
      _bufferLen += take;
      offset += take;
      // 缓冲未满（或刚好吃掉这段输入）时先不压缩：要等后续字节来了才知道这一块
      // 是不是这个 chunk 的最后一块，而最后一块要带 CHUNK_END。
      if (_bufferLen < _blockLen || offset == end) return;
      // 缓冲已满且后面还有字节，因此它不是最后一块，可以直接压缩。
      _cv = _cvFor(_cv, _buffer, 0, _blockLen, _chunk, _blockFlags);
      _blocks++;
      _bufferLen = 0;
    }
    while (end - offset > _blockLen) {
      _cv = _cvFor(_cv, bytes, offset, _blockLen, _chunk, _blockFlags);
      _blocks++;
      offset += _blockLen;
    }
    _bufferLen = end - offset;
    _buffer.setRange(0, _bufferLen, bytes, offset);
  }

  int get _blockFlags => _blocks == 0 ? _chunkStart : 0;

  _Output _chunkOutput() => _Output(
    _cv,
    _wordsFromBytes(_buffer, 0, _bufferLen),
    _chunk,
    _bufferLen,
    _chunkEnd | _blockFlags,
  );

  /// 完成当前 chunk：把它的链值并入子树栈，合并所有能合并的成对子树。
  void _pushChunk() {
    var cv = _chunkOutput().chainingValue();
    var total = _chunk + 1;
    while (total & 1 == 0) {
      cv = _parentOutput(_stack.removeLast(), cv).chainingValue();
      total >>= 1;
    }
    _stack.add(cv);
    _chunk++;
    _cv = List<int>.of(_iv);
    _blocks = 0;
    _bufferLen = 0;
  }
}

/// 父节点输出：左子树链值在前 8 字，右子树链值在后 8 字。
_Output _parentOutput(List<int> left, List<int> right) =>
    _Output(List<int>.of(_iv), [...left, ...right], 0, _blockLen, _parent);

String blake3Hex(List<int> input) =>
    blake3Hash(input).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
