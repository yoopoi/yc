import 'photo_formats.dart';

/// Supported decoders are selected from the shared file name, never from
/// decoder options or absolute paths passed by the browsing device.
String? thumbnailKind(String name) {
  final i = name.lastIndexOf('.');
  if (i < 0) return null;
  return switch (name.substring(i + 1).toLowerCase()) {
    'png' ||
    'apng' ||
    'jpg' ||
    'jpeg' ||
    'jfif' ||
    'webp' ||
    'gif' ||
    'avif' ||
    'bmp' ||
    'tif' ||
    'tiff' ||
    'ico' => 'image',
    final ext when cameraExtensions.contains(ext) => 'image',
    'mp4' ||
    'm4v' ||
    'mov' ||
    'mkv' ||
    'webm' ||
    'avi' ||
    '3gp' ||
    '3gpp' ||
    'wmv' ||
    'mpeg' ||
    'mpg' ||
    'ts' ||
    'm2ts' => 'video',
    'pdf' => 'pdf',
    'doc' || 'docx' || 'docm' || 'dotx' => 'word',
    'xls' || 'xlsx' || 'xlsm' || 'xltx' => 'sheet',
    'ppt' || 'pptx' || 'pptm' || 'ppsx' || 'potx' => 'slide',
    _ => null,
  };
}

bool officeKind(String kind) => const {'word', 'sheet', 'slide'}.contains(kind);
