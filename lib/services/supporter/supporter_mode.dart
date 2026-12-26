/// Personal Linux Plex-only lean build: Supporter theme/icon perks are free
/// and unlocked without any App Store / Google Play IAP plugins.
enum SupporterMode {
  off,
  unlocked,
}

const SupporterMode supporterBuildMode = SupporterMode.unlocked;

enum SupporterAvailability {
  hidden,
  free,
}

SupporterAvailability supporterAvailabilityFor(SupporterMode mode, {required bool isPackagedInstall}) => switch (mode) {
  SupporterMode.off => SupporterAvailability.hidden,
  SupporterMode.unlocked => SupporterAvailability.free,
};
