part of 'subtitle_memory_engine.dart';

extension _SubtitleMemoryEnginePreparation on SubtitleMemoryEngine {
  Future<_PreparedMemorySlot> _prepareSlot(
    SubtitleSlotRequest request, {
    required bool Function() isStillCurrent,
    void Function(String)? onDecoded,
  }) async {
    if (request.existingTrackId != null) {
      return _PreparedMemorySlot(existingTrackId: request.existingTrackId, displayTitle: request.displayTitle);
    }

    Uint8List rawBytes;
    final trimmedLocalPath = request.localFilePath?.trim();
    if (request.loadBytes != null) {
      rawBytes = await request.loadBytes!();
    } else if (trimmedLocalPath != null && trimmedLocalPath.isNotEmpty) {
      rawBytes = await File(trimmedLocalPath).readAsBytes();
    } else {
      throw StateError('字幕槽位既未指定轨道 ID，也未提供字节加载源');
    }

    final useIsolate = rawBytes.length >= SubtitleMemoryEngine._isolateOffloadBytes;
    final fileNameHint = request.fileName ?? trimmedLocalPath;
    final openCcArchive = request.openCcMode == SubtitleOpenCcMode.none ? null : await OpenCcDictionaries.prepare();
    final needsFontHook = (request.enableCloudSubset && cloudSubsetTransform != null) || onAssContentPrepared != null;

    // 无字体处理钩子时只启动一次后台任务。需要查询缓存时一并带回原文，避免二次解码。
    if (useIsolate && legacyCodePageDecoder == null && !needsFontHook) {
      final keepOriginal = onDecoded != null;
      final openCcMode = request.openCcMode;
      final forceOverride = request.forceOverrideSubsetGuard;
      final transform = request.timelineTransform;
      Future<
        ({
          DetectedTextCharset charset,
          String? original,
          String content,
          String sha1Hex,
          SubtitleSubsetState subsetState,
          String? openCcSkipReason,
        })?
      >
      processInWorker(Uint8List? legacyArchive) {
        final transferable = TransferableTypedData.fromList([rawBytes]);
        return Isolate.run(() {
          final bytes = transferable.materialize().asUint8List();
          final unicode = MultibyteTextDecoder.decodeUnicode(bytes);
          if (unicode == null && legacyArchive == null) return null;
          if (legacyArchive != null) {
            LegacyCodePageTables.usePrepared(legacyArchive);
          }
          final decoded = unicode ?? MultibyteTextDecoder.decodeWithInfo(bytes);
          final format = SubtitleTimelineRemapper.detectFormat(decoded.text, fileName: fileNameHint);
          final out = SubtitleMemoryEngine._processAndRemapText(
            workingText: decoded.text,
            openCcMode: openCcMode,
            forceOverrideSubsetGuard: forceOverride,
            timelineTransform: transform,
            detectedFormat: format,
            openCcArchive: openCcArchive,
            fileName: fileNameHint,
          );
          return (
            charset: decoded.charset,
            original: keepOriginal ? decoded.text : null,
            content: out.content,
            sha1Hex: out.sha1Hex,
            subsetState: out.subsetState,
            openCcSkipReason: out.openCcSkipReason,
          );
        });
      }

      final result = await processInWorker(null) ?? (await processInWorker(await LegacyCodePageTables.prepare()))!;
      if (result.original case final original?) onDecoded?.call(original);
      return _PreparedMemorySlot(
        sourceFilePath: trimmedLocalPath,
        processedContent: result.content,
        contentSha1: result.sha1Hex,
        decodedCharset: result.charset,
        subsetState: result.subsetState,
        openCcSkipReason: result.openCcSkipReason,
        displayTitle: request.displayTitle ?? request.fileName,
        hasTimelineRemap: request.hasTimelineRemap,
        cloudSubsetApplied: false,
        isDerivedVariant: request.openCcMode != SubtitleOpenCcMode.none || request.hasTimelineRemap,
      );
    }

    final decoded = await MultibyteTextDecoder.decodeWithInfoAsync(
      rawBytes,
      legacyDecoder: legacyCodePageDecoder,
      offload: useIsolate,
    );
    onDecoded?.call(decoded.text);
    var workingText = decoded.text;
    var cloudApplied = false;

    final detectedFormat = SubtitleTimelineRemapper.detectFormat(workingText, fileName: fileNameHint);

    // 先确定整集实际需要的文字，再请求字库。回包已经按目标正文提取字体，禁止二次转换。
    var remainingMode = request.openCcMode;
    if (request.enableCloudSubset &&
        detectedFormat == SubtitleTextFormat.ass &&
        cloudSubsetTransform != null &&
        !SubtitleContentProcessor.hasEmbeddedFonts(workingText) &&
        isStillCurrent()) {
      final input = remainingMode == SubtitleOpenCcMode.none
          ? workingText
          : await SubtitleMemoryEngine._convertSubsetInput(
              workingText,
              remainingMode,
              request.forceOverrideSubsetGuard,
              openCcArchive!,
            );
      if (input != null && isStillCurrent()) {
        remainingMode = SubtitleOpenCcMode.none;
        workingText = input;
        final subsetted = await cloudSubsetTransform!(input);
        if (subsetted != null && subsetted.isNotEmpty && isStillCurrent()) {
          if (await SubtitleMemoryEngine._hasMissingGlyphs(subsetted)) {
            return const _PreparedMemorySlot(openCcSkipReason: SubtitleContentProcessor.missingGlyphs);
          }
          workingText = subsetted;
          cloudApplied = true;
        }
      }
    }

    final textForWorker = workingText;
    final openCcMode = remainingMode;
    final remainingArchive = openCcMode == SubtitleOpenCcMode.none ? null : openCcArchive;
    final forceOverride = request.forceOverrideSubsetGuard;
    final transform = request.timelineTransform;
    // 小字幕经云端补入嵌入字体后可能扩展到数十 MiB。
    final out = useIsolate || textForWorker.length >= SubtitleMemoryEngine._isolateOffloadBytes
        ? await Isolate.run(
            () => SubtitleMemoryEngine._processAndRemapText(
              workingText: textForWorker,
              openCcMode: openCcMode,
              forceOverrideSubsetGuard: forceOverride,
              timelineTransform: transform,
              detectedFormat: detectedFormat,
              openCcArchive: remainingArchive,
              fileName: fileNameHint,
            ),
          )
        : SubtitleMemoryEngine._processAndRemapText(
            workingText: textForWorker,
            openCcMode: openCcMode,
            forceOverrideSubsetGuard: forceOverride,
            timelineTransform: transform,
            detectedFormat: detectedFormat,
            openCcArchive: remainingArchive,
            fileName: fileNameHint,
          );

    // 过期或缺字的结果不参与字库切换，也不覆盖当前轨道的字体目录。
    if (detectedFormat == SubtitleTextFormat.ass &&
        onAssContentPrepared != null &&
        out.openCcSkipReason != SubtitleContentProcessor.missingGlyphs &&
        SubtitleContentProcessor.hasEmbeddedFonts(workingText) &&
        isStillCurrent()) {
      await onAssContentPrepared!(workingText);
    }

    return _PreparedMemorySlot(
      sourceFilePath: trimmedLocalPath,
      processedContent: out.content,
      contentSha1: out.sha1Hex,
      decodedCharset: decoded.charset,
      subsetState: out.subsetState,
      openCcSkipReason: out.openCcSkipReason,
      displayTitle: request.displayTitle ?? request.fileName,
      hasTimelineRemap: request.hasTimelineRemap,
      cloudSubsetApplied: cloudApplied,
      isDerivedVariant: request.openCcMode != SubtitleOpenCcMode.none || request.hasTimelineRemap,
    );
  }
}
