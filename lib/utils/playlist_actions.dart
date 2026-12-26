import 'package:flutter/material.dart';

import '../i18n/strings.g.dart';
import '../media/media_playlist.dart';
import '../media/media_server_client.dart';
import 'app_logger.dart';
import 'dialogs.dart';
import 'snackbar_helper.dart';

/// Confirm-and-delete flow for a playlist: confirmation dialog (titled by the
/// caller — the detail screen and the context menu use different strings),
/// [MediaServerClient.deletePlaylist], then success/error snackbars. Runs
/// [onDeleted] only after a confirmed successful delete; the detail screen
/// pops itself, the context menu triggers a list refresh.
Future<void> deletePlaylistWithConfirm(
  BuildContext context, {
  required MediaServerClient client,
  required MediaPlaylist playlist,
  required String confirmTitle,
  required VoidCallback onDeleted,
}) async {
  final confirmed = await showDeleteConfirmation(
    context,
    title: confirmTitle,
    message: t.playlists.deleteMessage(name: playlist.title),
  );
  if (!confirmed || !context.mounted) return;

  bool success = false;
  try {
    success = await client.deletePlaylist(playlist);
  } catch (e) {
    appLogger.e('Failed to delete playlist', error: e);
  }

  if (!context.mounted) return;
  if (success) {
    showSuccessSnackBar(context, t.playlists.deleted);
    onDeleted();
  } else {
    showErrorSnackBar(context, t.playlists.errorDeleting);
  }
}
