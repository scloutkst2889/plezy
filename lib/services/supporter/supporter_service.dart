import 'package:flutter/foundation.dart';

import '../../mixins/disposable_change_notifier_mixin.dart';
import '../settings_service.dart';
import 'supporter_mode.dart';

/// Zero-plugin SupporterService for the personal Linux lean build: preset/custom
/// themes and alternate app icons are permanently unlocked (`free`).
class SupporterService extends ChangeNotifier with DisposableChangeNotifierMixin {
  SupporterService() : availability = SupporterAvailability.free;

  @visibleForTesting
  SupporterService.forTesting({this.availability = SupporterAvailability.free});

  final SupporterAvailability availability;

  bool get isAvailable => availability != SupporterAvailability.hidden;

  bool get isUnlocked => availability == SupporterAvailability.free;

  Future<void> init() async {}

  static bool startupUnlocked(SettingsService settings) => true;
}
