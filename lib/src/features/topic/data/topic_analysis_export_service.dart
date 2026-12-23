import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:intl/intl.dart';
import 'package:logger/logger.dart';

import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/features/topic/data/topic_analysis_report_file.dart';

/// Handles the file dialog + read/write behind the topic analysis
/// export/import feature. Serialization and validation live in
/// [TopicAnalysisReportFile]; this service only orchestrates the I/O.
class TopicAnalysisExportService {
  final Logger _logger = getIt.isRegistered<Logger>()
      ? getIt<Logger>()
      : Logger();

  /// Exports [file] to a `.json` file.
  ///
  /// Returns the path of the written file, or `null` if the user cancelled the
  /// save dialog. Throws if the file cannot be written.
  Future<String?> export(
    TopicAnalysisReportFile file, {
    required String dialogTitle,
  }) => saveJson(
    file.toJson(),
    name: '${file.report.topic}_analysis',
    dialogTitle: dialogTitle,
  );

  /// Writes [json] to a file chosen by the user; [name] and the current time
  /// make up the suggested file name.
  ///
  /// Returns the path of the written file, or `null` if the user cancelled the
  /// save dialog. Throws if the file cannot be written.
  Future<String?> saveJson(
    String json, {
    required String name,
    required String dialogTitle,
  }) async {
    final timestampStr = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    final outputFile = await FilePicker.saveFile(
      dialogTitle: dialogTitle,
      fileName: '${_sanitizeFileName(name)}_$timestampStr.json',
      type: FileType.custom,
      allowedExtensions: ['json'],
    );

    if (outputFile == null) return null; // user cancelled

    try {
      await File(outputFile).writeAsString(json);
    } catch (e, st) {
      _logger.e(
        'Failed to write report to $outputFile',
        error: e,
        stackTrace: st,
      );
      rethrow;
    }

    _logger.i('Exported report to $outputFile');
    return outputFile;
  }

  /// Prompts the user to pick an analysis report file and parses it.
  ///
  /// Returns the parsed [TopicAnalysisReportFile], or `null` if the user
  /// cancelled the picker. Throws a [TopicAnalysisImportError] if the chosen
  /// file is not a valid, supported analysis report.
  Future<TopicAnalysisReportFile?> importFile({
    required String dialogTitle,
  }) async {
    final content = await pickJson(dialogTitle: dialogTitle);
    return content == null ? null : TopicAnalysisReportFile.fromJson(content);
  }

  /// Returns the text of a `.json` file picked by the user, or `null` if the
  /// user cancelled. Throws a [TopicAnalysisImportError] if it is unreadable.
  Future<String?> pickJson({required String dialogTitle}) async {
    final result = await FilePicker.pickFiles(
      dialogTitle: dialogTitle,
      allowMultiple: false,
      type: FileType.custom,
      allowedExtensions: ['json'],
      withData: true,
    );

    if (result == null || result.files.isEmpty) return null; // user cancelled

    final picked = result.files.single;
    final List<int>? bytes =
        picked.bytes ??
        (picked.path != null ? File(picked.path!).readAsBytesSync() : null);
    if (bytes == null) {
      throw const TopicAnalysisImportError(
        TopicAnalysisImportErrorKind.malformed,
        detail: 'could not read file',
      );
    }

    try {
      return utf8.decode(bytes);
    } catch (_) {
      throw const TopicAnalysisImportError(
        TopicAnalysisImportErrorKind.malformed,
        detail: 'not valid text',
      );
    }
  }

  String _sanitizeFileName(String name) =>
      name.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
}
