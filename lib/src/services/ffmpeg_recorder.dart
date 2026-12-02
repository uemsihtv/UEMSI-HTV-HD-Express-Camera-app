import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';

import 'firmware_frame_crop.dart';

class FfmpegRecordResult {
  const FfmpegRecordResult({
    required this.sessionId,
    required this.recentLogs,
    required this.done,
  });

  final int sessionId;
  final List<String> recentLogs;

  /// Completes when the FFmpeg session has actually exited (finished writing
  /// the file), whether it ended normally, failed, or was cancelled.
  final Future<void> done;
}

class FfmpegRecorder {
  static Future<FfmpegRecordResult> startRtspToMp4VideoOnly({
    required String uri,
    required String outPath,
    required void Function(String line) onLogLine,
  }) async {
    final recent = <String>[];

    // TCP is more reliable for FFmpeg→MP4 mux; live preview may still use UDP in media_kit.
    // After releasing the player connection on Android, TCP works well for the recorder.
    const rtspTransport = 'tcp';

    // Must re-encode to apply crop (stream copy cannot filter). Crop bottom strip
    // to hide firmware blue OSD line; keep top [kFirmwareBottomCropKeepTop].
    final cropFilter = firmwareBottomCropFilter();

    final args = <String>[
      '-y',
      '-hide_banner',
      '-loglevel',
      'info',
      // Do not use -stimeout here: mobile FFmpeg Kit builds often report "Option not found"
      // (it is not a global flag in those builds). RTSP timeout is handled by demuxer defaults.
      '-rtsp_transport',
      rtspTransport,
      '-i',
      uri,
      // Stream contains A-law audio; MP4 cannot store it. Record video-only.
      '-map',
      '0:v:0',
      '-an',
      '-sn',
      '-dn',
      '-vf',
      cropFilter,
      '-c:v',
      'libx264',
      '-preset',
      'ultrafast',
      '-crf',
      '23',
      '-pix_fmt',
      'yuv420p',
      '-f',
      'mp4',
      '-movflags',
      '+frag_keyframe+empty_moov+default_base_moof',
      outPath,
    ];

    final cmd = args.map((s) => s.contains(' ') ? '"$s"' : s).join(' ');

    final finished = Completer<void>();

    dynamic session;
    session = await FFmpegKit.executeAsync(
      cmd,
      (s) async {
        // Session exited: the file (trailer / last fragment) is final now.
        if (!finished.isCompleted) finished.complete();
        // Failures are surfaced to the caller via the log lines.
      },
      (log) {
        final msg = log.getMessage().trim();
        if (msg.isEmpty) return;
        recent.add(msg);
        if (recent.length > 60) recent.removeAt(0);
        onLogLine(msg);
      },
    );

    return FfmpegRecordResult(
      sessionId: session.getSessionId(),
      recentLogs: List<String>.unmodifiable(recent),
      done: finished.future,
    );
  }

  /// Makes a finished recording safe to hand to the photo library.
  ///
  /// The live recorder writes a fragmented MP4 (so a cancelled recording is
  /// still readable). Photos can reject such files (PHPhotosErrorDomain 3302)
  /// when they are cut mid-fragment or contain no video yet. This verifies the
  /// file has real video, then remuxes it (stream copy, no re-encode) into a
  /// standard MP4 with the index up front.
  ///
  /// Returns the path of the ready file, or null if the recording has no usable
  /// video (for example it was stopped before the first frames were written).
  static Future<String?> remuxForGallery(String inPath) async {
    final inFile = File(inPath);
    if (!await inFile.exists() || await inFile.length() == 0) return null;

    final info = await FFprobeKit.getMediaInformation(inPath);
    final duration = double.tryParse(
      info.getMediaInformation()?.getDuration() ?? '',
    );
    if (duration == null || duration <= 0) return null;

    final outPath = inPath.toLowerCase().endsWith('.mp4')
        ? '${inPath.substring(0, inPath.length - 4)}_ready.mp4'
        : '${inPath}_ready.mp4';
    final outFile = File(outPath);
    if (await outFile.exists()) {
      try {
        await outFile.delete();
      } catch (_) {}
    }

    final session = await FFmpegKit.execute(
      '-y -hide_banner -loglevel error -i "$inPath" '
      '-c copy -movflags +faststart "$outPath"',
    );
    final rc = await session.getReturnCode();
    if (!ReturnCode.isSuccess(rc)) return null;
    if (!await outFile.exists() || await outFile.length() < 1024) return null;
    return outPath;
  }

  static Future<void> stop({int? sessionId}) async {
    if (sessionId != null) {
      await FFmpegKit.cancel(sessionId);
    } else {
      await FFmpegKit.cancel();
    }
  }
}
