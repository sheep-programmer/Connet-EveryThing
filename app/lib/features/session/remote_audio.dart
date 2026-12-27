import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// The remote protocol carries signed, interleaved 16-bit little-endian PCM.
class RemotePcm {
  RemotePcm._(this.bytes, this.sampleRate, this.channels);
  final Uint8List bytes;
  final int sampleRate;
  final int channels;
  static const maxBytes = 8 * 1024 * 1024;

  factory RemotePcm.parse(Map data) {
    final rate = data['sample_rate'];
    final channels = data['channels'];
    final encoded = data['pcm_base64'];
    if (rate is! int ||
        rate < 8000 ||
        rate > 192000 ||
        channels is! int ||
        (channels != 1 && channels != 2) ||
        data['mime_type'] != 'audio/pcm;bits=16;endian=little' ||
        encoded is! String ||
        encoded.isEmpty ||
        encoded.length > ((maxBytes + 2) ~/ 3) * 4) {
      throw const FormatException('远端 PCM 格式无效或数据过大');
    }
    final pcm = base64Decode(encoded);
    if (pcm.isEmpty ||
        pcm.length > maxBytes ||
        pcm.length % (channels * 2) != 0) {
      throw const FormatException('远端 PCM 长度无效');
    }
    return RemotePcm._(pcm, rate, channels);
  }
  double get seconds => bytes.length / (sampleRate * channels * 2);
  int get peak {
    final view = ByteData.sublistView(bytes);
    var peak = 0;
    for (var i = 0; i < bytes.length; i += 2) {
      final value = view.getInt16(i, Endian.little).abs();
      if (value > peak) peak = value;
    }
    return peak;
  }
}

class RemoteAudioPlayer {
  static const channel = MethodChannel('dev.cet.cet_app/remote_media');
  static int _nextId = 0;
  final String _owner = 'audio-${++_nextId}';
  Future<void> play(RemotePcm pcm) async {
    await channel.invokeMethod<void>('playPcm', {
      'owner': _owner,
      'pcm': pcm.bytes,
      'sampleRate': pcm.sampleRate,
      'channels': pcm.channels,
    });
  }

  Future<void> stop() async {
    try {
      await channel.invokeMethod<void>('stopAudio', {'owner': _owner});
    } on MissingPluginException {
      // A player that never started still has a valid idempotent stop.
    }
  }
}
