import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/presentation/player/player_page.dart';

/// Media opens with the picture alone. Tests of what the controls do open it
/// and then ask for them, as a viewer does.
extension ShownControls on PlayerPageState {
  Future<void> openFileShown() async {
    await openFile();
    if (mounted) showControls();
  }

  Future<void> playSelectionShown(SourceSelection selection) async {
    await playSelection(selection);
    if (mounted) showControls();
  }
}
