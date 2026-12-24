import 'package:nipaplay/utils/local_subtitle_candidates.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';

export 'package:nipaplay/utils/subtitle_language_utils.dart'
    show subtitleLanguage;

const subtitleFormats = supportedSubtitleExtensions;

Future<List<LocalSubtitleCandidate>> subtitleCandidates(String video) =>
    localSubtitleCandidates(video, includeLanguageFolders: true);
