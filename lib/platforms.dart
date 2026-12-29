/// Stable names used by discovery, invitations and relays. A platform is not
/// an authorization grant. Device identity and pairing are checked separately.
const desktopPlatforms = {'Windows', 'macOS', 'Linux'};
const mobilePlatforms = {'Android', 'iOS'};

bool isDesktopPlatform(Object? value) => desktopPlatforms.contains(value);
bool isMobilePlatform(Object? value) => mobilePlatforms.contains(value);
bool isSupportedPlatform(Object? value) =>
    isDesktopPlatform(value) || isMobilePlatform(value);

/// These flags are local host features. They must never come from a remote
/// advertisement. Older Windows hosts implement all three by default.
enum ChatFileAction { drop, dragOut, reveal }

Set<ChatFileAction> chatFileActions(Object? platform, Object? reported) {
  if (!isDesktopPlatform(platform)) return const {};
  if (reported == null && platform == 'Windows') {
    return ChatFileAction.values.toSet();
  }
  if (reported is! List) return const {};
  return {
    for (final action in ChatFileAction.values)
      if (reported.contains(action.name)) action,
  };
}
