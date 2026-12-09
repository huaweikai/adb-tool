import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Pure-Dart ISO/IEC 18004 QR Code encoder (Byte mode, ECC Level M, Versions 1–6).
/// Supports up to 106 UTF-8 bytes — ideal for LAN certificate URLs such as
/// `http://192.168.1.10:8899/` with zero third-party dependencies.
class QrMatrix {
  final int version;
  final int size;
  final List<List<bool>> modules;

  const QrMatrix({
    required this.version,
    required this.size,
    required this.modules,
  });

  /// Encodes [text] into a scannable QR matrix using Byte mode and ECC Level M.
  factory QrMatrix.encode(String text) {
    final payload = Uint8List.fromList(utf8.encode(text));
    final spec = _selectVersionSpec(payload.length);
    final dataCodewords = _buildDataCodewords(payload, spec);
    final interleaved = _addErrorCorrectionAndInterleave(dataCodewords, spec);

    final size = spec.size;
    final isFunction = List.generate(size, (_) => List.filled(size, false));
    final baseModules = List.generate(size, (_) => List.filled(size, false));

    _placeFunctionPatterns(baseModules, isFunction, spec);
    _placeDataBits(baseModules, isFunction, interleaved, size);

    // Evaluate all 8 standard mask patterns and pick the lowest penalty score.
    List<List<bool>>? bestModules;
    int bestPenalty = 1 << 30;
    for (int mask = 0; mask < 8; mask++) {
      final candidate = List.generate(
        size,
        (r) => List<bool>.from(baseModules[r]),
      );
      _applyMask(candidate, isFunction, mask, size);
      _placeFormatBits(candidate, mask, size);
      final penalty = _computePenalty(candidate, size);
      if (penalty < bestPenalty) {
        bestPenalty = penalty;
        bestModules = candidate;
      }
    }

    return QrMatrix(
      version: spec.version,
      size: size,
      modules: bestModules!,
    );
  }
}

class _QrVersionSpec {
  final int version;
  final int size;
  final int dataCodewords;
  final int ecPerBlock;
  final int numBlocks;
  final List<int> alignmentCenters;

  const _QrVersionSpec({
    required this.version,
    required this.size,
    required this.dataCodewords,
    required this.ecPerBlock,
    required this.numBlocks,
    required this.alignmentCenters,
  });

  int get dataCodewordsPerBlock => dataCodewords ~/ numBlocks;
  int get maxByteCapacity => dataCodewords - 2;
}

// ISO/IEC 18004 Table 9 — ECC Level M, Versions 1–6 (all have uniform blocks).
const List<_QrVersionSpec> _versionSpecsLevelM = [
  _QrVersionSpec(
    version: 1,
    size: 21,
    dataCodewords: 16,
    ecPerBlock: 10,
    numBlocks: 1,
    alignmentCenters: [],
  ),
  _QrVersionSpec(
    version: 2,
    size: 25,
    dataCodewords: 28,
    ecPerBlock: 16,
    numBlocks: 1,
    alignmentCenters: [6, 18],
  ),
  _QrVersionSpec(
    version: 3,
    size: 29,
    dataCodewords: 44,
    ecPerBlock: 26,
    numBlocks: 1,
    alignmentCenters: [6, 22],
  ),
  _QrVersionSpec(
    version: 4,
    size: 33,
    dataCodewords: 64,
    ecPerBlock: 18,
    numBlocks: 2,
    alignmentCenters: [6, 26],
  ),
  _QrVersionSpec(
    version: 5,
    size: 37,
    dataCodewords: 86,
    ecPerBlock: 24,
    numBlocks: 2,
    alignmentCenters: [6, 30],
  ),
  _QrVersionSpec(
    version: 6,
    size: 41,
    dataCodewords: 108,
    ecPerBlock: 16,
    numBlocks: 4,
    alignmentCenters: [6, 34],
  ),
];

_QrVersionSpec _selectVersionSpec(int byteLen) {
  for (final spec in _versionSpecsLevelM) {
    if (byteLen <= spec.maxByteCapacity) {
      return spec;
    }
  }
  throw ArgumentError(
    'QR payload too long ($byteLen bytes; max ${_versionSpecsLevelM.last.maxByteCapacity})',
  );
}

Uint8List _buildDataCodewords(Uint8List payload, _QrVersionSpec spec) {
  final bits = <int>[];
  void pushBits(int value, int count) {
    for (int i = count - 1; i >= 0; i--) {
      bits.add((value >> i) & 1);
    }
  }

  // Byte mode indicator (0100) + 8-bit character count (Versions 1–9).
  pushBits(0x4, 4);
  pushBits(payload.length, 8);
  for (final b in payload) {
    pushBits(b, 8);
  }

  final totalDataBits = spec.dataCodewords * 8;
  // Terminator (up to 4 zero bits).
  final termLen = (totalDataBits - bits.length).clamp(0, 4);
  pushBits(0, termLen);

  // Pad to byte boundary.
  while (bits.length % 8 != 0) {
    bits.add(0);
  }

  final out = Uint8List(spec.dataCodewords);
  int idx = 0;
  for (int i = 0; i < bits.length; i += 8) {
    int byte = 0;
    for (int b = 0; b < 8; b++) {
      byte = (byte << 1) | bits[i + b];
    }
    out[idx++] = byte;
  }

  // Alternating pad bytes 0xEC and 0x11.
  const padBytes = [0xEC, 0x11];
  int padIdx = 0;
  while (idx < spec.dataCodewords) {
    out[idx++] = padBytes[padIdx % 2];
    padIdx++;
  }
  return out;
}

// GF(256) arithmetic with primitive polynomial 0x11D.
final _gfTables = _buildGfTables();

({Uint8List exp, Uint8List log}) _buildGfTables() {
  final exp = Uint8List(512);
  final log = Uint8List(256);
  int x = 1;
  for (int i = 0; i < 255; i++) {
    exp[i] = x;
    log[x] = i;
    x <<= 1;
    if ((x & 0x100) != 0) {
      x ^= 0x11D;
    }
  }
  for (int i = 255; i < 512; i++) {
    exp[i] = exp[i - 255];
  }
  return (exp: exp, log: log);
}

int _gfMul(int a, int b) {
  if (a == 0 || b == 0) return 0;
  return _gfTables.exp[_gfTables.log[a] + _gfTables.log[b]];
}

/// Computes Reed-Solomon generator polynomial coefficients (excluding leading 1).
Uint8List _rsGeneratorPoly(int degree) {
  var poly = Uint8List.fromList([1]);
  for (int i = 0; i < degree; i++) {
    final next = Uint8List(poly.length + 1);
    final root = _gfTables.exp[i];
    for (int j = 0; j < poly.length; j++) {
      next[j] ^= poly[j];
      next[j + 1] ^= _gfMul(poly[j], root);
    }
    poly = next;
  }
  return Uint8List.sublistView(poly, 1);
}

/// Computes [ecCount] Reed-Solomon error-correction codewords for [data].
Uint8List qrComputeReedSolomon(Uint8List data, int ecCount) {
  final gen = _rsGeneratorPoly(ecCount);
  final rem = Uint8List(ecCount);
  for (final byte in data) {
    final factor = byte ^ rem[0];
    for (int i = 0; i < ecCount - 1; i++) {
      rem[i] = rem[i + 1] ^ _gfMul(gen[i], factor);
    }
    rem[ecCount - 1] = _gfMul(gen[ecCount - 1], factor);
  }
  return rem;
}

Uint8List _addErrorCorrectionAndInterleave(
  Uint8List dataCodewords,
  _QrVersionSpec spec,
) {
  final blockDataLen = spec.dataCodewordsPerBlock;
  final dataBlocks = <Uint8List>[];
  final ecBlocks = <Uint8List>[];

  for (int b = 0; b < spec.numBlocks; b++) {
    final start = b * blockDataLen;
    final block = Uint8List.sublistView(dataCodewords, start, start + blockDataLen);
    dataBlocks.add(block);
    ecBlocks.add(qrComputeReedSolomon(block, spec.ecPerBlock));
  }

  final out = <int>[];
  for (int i = 0; i < blockDataLen; i++) {
    for (final block in dataBlocks) {
      out.add(block[i]);
    }
  }
  for (int i = 0; i < spec.ecPerBlock; i++) {
    for (final ec in ecBlocks) {
      out.add(ec[i]);
    }
  }
  return Uint8List.fromList(out);
}

void _placeFunctionPatterns(
  List<List<bool>> modules,
  List<List<bool>> isFunction,
  _QrVersionSpec spec,
) {
  final size = spec.size;

  void setFunc(int r, int c, bool dark) {
    if (r < 0 || r >= size || c < 0 || c >= size) return;
    modules[r][c] = dark;
    isFunction[r][c] = true;
  }

  // 1. Finder patterns (7x7) + 1-module white separator around each.
  void drawFinder(int top, int left) {
    for (int dr = -1; dr <= 7; dr++) {
      for (int dc = -1; dc <= 7; dc++) {
        final r = top + dr;
        final c = left + dc;
        if (r < 0 || r >= size || c < 0 || c >= size) continue;
        final dist = dr < 0 || dr > 6 || dc < 0 || dc > 6
            ? 4
            : (dr - 3).abs() > (dc - 3).abs()
                ? (dr - 3).abs()
                : (dc - 3).abs();
        setFunc(r, c, dist != 2 && dist != 4);
      }
    }
  }

  drawFinder(0, 0);
  drawFinder(0, size - 7);
  drawFinder(size - 7, 0);

  // 2. Timing patterns (row 6 and col 6).
  for (int i = 8; i < size - 8; i++) {
    final dark = i % 2 == 0;
    setFunc(6, i, dark);
    setFunc(i, 6, dark);
  }

  // 3. Alignment patterns (Versions 2+).
  final centers = spec.alignmentCenters;
  for (final cy in centers) {
    for (final cx in centers) {
      // Skip centers overlapping the three finder patterns.
      final overlapsTopLeft = cy <= 8 && cx <= 8;
      final overlapsTopRight = cy <= 8 && cx >= size - 9;
      final overlapsBottomLeft = cy >= size - 9 && cx <= 8;
      if (overlapsTopLeft || overlapsTopRight || overlapsBottomLeft) continue;
      for (int dr = -2; dr <= 2; dr++) {
        for (int dc = -2; dc <= 2; dc++) {
          final dist = dr.abs() > dc.abs() ? dr.abs() : dc.abs();
          setFunc(cy + dr, cx + dc, dist != 1);
        }
      }
    }
  }

  // 4. Reserve format info areas (filled after mask selection) + fixed dark module.
  for (int i = 0; i <= 8; i++) {
    if (i != 6) {
      isFunction[8][i] = true;
      isFunction[i][8] = true;
    }
  }
  for (int i = size - 8; i < size; i++) {
    isFunction[8][i] = true;
  }
  for (int i = size - 7; i < size; i++) {
    isFunction[i][8] = true;
  }
  setFunc(size - 8, 8, true); // Fixed dark module at (4*version + 9, 8)
}

void _placeDataBits(
  List<List<bool>> modules,
  List<List<bool>> isFunction,
  Uint8List codewords,
  int size,
) {
  int bitIndex = 0;
  final totalBits = codewords.length * 8;
  bool upward = true;

  for (int right = size - 1; right >= 1; right -= 2) {
    if (right == 6) right = 5; // Skip vertical timing column
    for (int step = 0; step < size; step++) {
      final row = upward ? (size - 1 - step) : step;
      for (int dx = 0; dx < 2; dx++) {
        final col = right - dx;
        if (isFunction[row][col]) continue;
        bool dark = false;
        if (bitIndex < totalBits) {
          final byte = codewords[bitIndex >> 3];
          dark = ((byte >> (7 - (bitIndex & 7))) & 1) != 0;
          bitIndex++;
        }
        modules[row][col] = dark;
      }
    }
    upward = !upward;
  }
}

void _applyMask(
  List<List<bool>> modules,
  List<List<bool>> isFunction,
  int mask,
  int size,
) {
  for (int r = 0; r < size; r++) {
    for (int c = 0; c < size; c++) {
      if (isFunction[r][c]) continue;
      bool invert;
      switch (mask) {
        case 0:
          invert = (r + c) % 2 == 0;
          break;
        case 1:
          invert = r % 2 == 0;
          break;
        case 2:
          invert = c % 3 == 0;
          break;
        case 3:
          invert = (r + c) % 3 == 0;
          break;
        case 4:
          invert = ((r ~/ 2) + (c ~/ 3)) % 2 == 0;
          break;
        case 5:
          invert = ((r * c) % 2) + ((r * c) % 3) == 0;
          break;
        case 6:
          invert = (((r * c) % 2) + ((r * c) % 3)) % 2 == 0;
          break;
        default:
          invert = (((r + c) % 2) + ((r * c) % 3)) % 2 == 0;
      }
      if (invert) {
        modules[r][c] = !modules[r][c];
      }
    }
  }
}

/// Computes the 15-bit format information word for ECC Level M (00) + [mask].
int qrFormatBitsLevelM(int mask) {
  final data = mask & 0x7; // ECC Level M = 0b00 in top 2 bits
  int rem = data;
  for (int i = 0; i < 10; i++) {
    rem = (rem << 1) ^ (((rem >> 9) & 1) * 0x537);
  }
  return ((data << 10) | rem) ^ 0x5412;
}

void _placeFormatBits(List<List<bool>> modules, int mask, int size) {
  final bits = qrFormatBitsLevelM(mask);

  // Copy 1: around top-left finder pattern (bit 14 = MSB at (8,0) .. bit 0 at (0,8)).
  const topLeftCoords = [
    [8, 0], [8, 1], [8, 2], [8, 3], [8, 4], [8, 5], [8, 7], [8, 8],
    [7, 8], [5, 8], [4, 8], [3, 8], [2, 8], [1, 8], [0, 8],
  ];
  for (int i = 0; i < 15; i++) {
    final dark = ((bits >> (14 - i)) & 1) != 0;
    modules[topLeftCoords[i][0]][topLeftCoords[i][1]] = dark;
  }

  // Copy 2: bottom-left vertical (bits 14..8) + top-right horizontal (bits 7..0).
  for (int i = 0; i < 7; i++) {
    final dark = ((bits >> (14 - i)) & 1) != 0;
    modules[size - 1 - i][8] = dark;
  }
  for (int i = 0; i < 8; i++) {
    final dark = ((bits >> (7 - i)) & 1) != 0;
    modules[8][size - 8 + i] = dark;
  }
}

int _computePenalty(List<List<bool>> modules, int size) {
  int penalty = 0;

  // Rule 1: 5+ consecutive same-color modules in rows and columns.
  for (int r = 0; r < size; r++) {
    int runLen = 1;
    for (int c = 1; c < size; c++) {
      if (modules[r][c] == modules[r][c - 1]) {
        runLen++;
      } else {
        if (runLen >= 5) penalty += 3 + (runLen - 5);
        runLen = 1;
      }
    }
    if (runLen >= 5) penalty += 3 + (runLen - 5);
  }
  for (int c = 0; c < size; c++) {
    int runLen = 1;
    for (int r = 1; r < size; r++) {
      if (modules[r][c] == modules[r - 1][c]) {
        runLen++;
      } else {
        if (runLen >= 5) penalty += 3 + (runLen - 5);
        runLen = 1;
      }
    }
    if (runLen >= 5) penalty += 3 + (runLen - 5);
  }

  // Rule 2: 2x2 blocks of same color.
  for (int r = 0; r < size - 1; r++) {
    for (int c = 0; c < size - 1; c++) {
      final v = modules[r][c];
      if (v == modules[r][c + 1] &&
          v == modules[r + 1][c] &&
          v == modules[r + 1][c + 1]) {
        penalty += 3;
      }
    }
  }

  // Rule 4: balance of dark vs light modules.
  int darkCount = 0;
  for (int r = 0; r < size; r++) {
    for (int c = 0; c < size; c++) {
      if (modules[r][c]) darkCount++;
    }
  }
  final total = size * size;
  final k = ((darkCount * 20 - total * 10).abs()) ~/ total;
  penalty += k * 10;

  return penalty;
}

/// Crisp, high-contrast QR Code widget rendered with a mandatory 4-module quiet zone.
class QrCodeView extends StatelessWidget {
  final String data;
  final double size;
  final Color foregroundColor;
  final Color backgroundColor;

  const QrCodeView({
    super.key,
    required this.data,
    this.size = 144,
    this.foregroundColor = Colors.black,
    this.backgroundColor = Colors.white,
  });

  @override
  Widget build(BuildContext context) {
    final matrix = QrMatrix.encode(data);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.black.withValues(alpha: 0.1)),
      ),
      child: CustomPaint(
        size: Size.square(size),
        painter: _QrCodePainter(
          matrix: matrix,
          foregroundColor: foregroundColor,
          backgroundColor: backgroundColor,
        ),
      ),
    );
  }
}

class _QrCodePainter extends CustomPainter {
  final QrMatrix matrix;
  final Color foregroundColor;
  final Color backgroundColor;

  const _QrCodePainter({
    required this.matrix,
    required this.foregroundColor,
    required this.backgroundColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bgPaint = Paint()..color = backgroundColor;
    canvas.drawRect(Offset.zero & size, bgPaint);

    const quietZone = 4;
    final totalModules = matrix.size + quietZone * 2;
    final cell = size.shortestSide / totalModules;
    final offsetX = (size.width - cell * totalModules) / 2;
    final offsetY = (size.height - cell * totalModules) / 2;

    final fgPaint = Paint()
      ..color = foregroundColor
      ..isAntiAlias = false;

    for (int r = 0; r < matrix.size; r++) {
      final row = matrix.modules[r];
      for (int c = 0; c < matrix.size; c++) {
        if (!row[c]) continue;
        final left = offsetX + (c + quietZone) * cell;
        final top = offsetY + (r + quietZone) * cell;
        // Slight +0.3px overlap eliminates hairline subpixel gaps on HiDPI screens.
        canvas.drawRect(
          Rect.fromLTWH(left, top, cell + 0.3, cell + 0.3),
          fgPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrCodePainter oldDelegate) {
    return oldDelegate.matrix.size != matrix.size ||
        oldDelegate.foregroundColor != foregroundColor ||
        oldDelegate.backgroundColor != backgroundColor ||
        oldDelegate.matrix != matrix;
  }
}
