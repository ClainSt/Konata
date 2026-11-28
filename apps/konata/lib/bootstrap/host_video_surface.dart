import 'package:flutter/widgets.dart';

Widget buildSharedVideoTextureSurface(BuildContext context, int? textureId) {
  if (textureId != null && textureId >= 0) {
    return Texture(textureId: textureId);
  }
  return const SizedBox.expand();
}
