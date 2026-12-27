// BTmus Jam (4.3, Ahmed item 6): real party mode. Pick connected
// phones, everyone plays the same song at the same moment through the
// whole queue, with a sync checker showing real per-phone drift.
// This screen is the full-page surface; the player options menu opens
// the same flow as a sheet (jam_options_sheet.dart).
import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/theme/btt_theme.dart';
import '../../app/widgets/bt_controls_family.dart';
import '../../app/widgets/bt_sea_widgets.dart';
import 'connect_service.dart';
import 'jam.dart';
import 'jam_options_sheet.dart';

class JamScreen extends StatefulWidget {
  const JamScreen({super.key, required this.service});
  final ConnectService service;

  @override
  State<JamScreen> createState() => _JamScreenState();
}

class _JamScreenState extends State<JamScreen> {
  final Set<String> _picked = {};
  bool _starting = false;
  String? _error;

  ConnectService get service => widget.service;

  Future<void> _start() async {
    if (_starting || _picked.isEmpty) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    final ok = await service.startJamWith(Set.of(_picked));
    if (!mounted) return;
    setState(() {
      _starting = false;
      if (!ok) _error = 'No phone could join. See the reason under each phone.';
    });
  }

  Widget _row({
    required int index,
    required IconData icon,
    required String label,
    String? sub,
    required VoidCallback? onTap,
    bool active = false,
  }) {
    const specs = [
      BtOilSpec.menuBlue,
      BtOilSpec.menuRed,
      BtOilSpec.menuBright,
      BtOilSpec.menuDeep,
      BtOilSpec.menuSoftRed,
    ];
    const ivory = Color(0xFFFAF9F5);
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: BtOilButton(
        spec: specs[index % specs.length],
        shape: BtOilShape.pill,
        width: double.infinity,
        height: sub == null ? 54 : 62,
        semanticLabel: label,
        active: active,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Icon(icon, color: ivory, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: ivory,
                            fontSize: 15,
                            fontWeight: FontWeight.w700)),
                    if (sub != null)
                      Text(sub,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: ivory.withValues(alpha: 0.8),
                              fontSize: 11.5)),
                  ],
                ),
              ),
              Icon(
                  active
                      ? Icons.check_circle_rounded
                      : Icons.chevron_right_rounded,
                  color: ivory.withValues(alpha: 0.9),
                  size: 20),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const BtEyebrow('BT Connect · Jam'),
        centerTitle: true,
      ),
      body: ListenableBuilder(
        listenable: service,
        builder: (context, _) {
          final peers = service.peers;
          return ListView(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 140),
            children: [
              Text('Jam', style: text.displayMedium),
              const SizedBox(height: BttSpacing.s8),
              Text(
                'Play the same song on two or more phones at the same '
                'moment, through the whole queue. Play, pause, seek '
                'and next song on the host move everyone. A checker '
                'measures real drift and corrects it. Same Wi-Fi '
                'only — nothing leaves your phones.',
                style: TextStyle(color: BttColors.gold, fontSize: 13.5),
              ),
              const SizedBox(height: BttSpacing.s24),
              if (service.jamGuest) ...[
                const BtEyebrow('In Jam'),
                const SizedBox(height: BttSpacing.s8),
                Text(
                  'In Jam with ${service.jamGuestHostName}. That phone '
                  'controls play, pause, seek and next song here. '
                  'Pausing here will be overridden — leave the Jam '
                  'to take back control.',
                  style: TextStyle(
                      color: BttColors.textSecondary,
                      fontSize: 13.5,
                      height: 1.45),
                ),
                const SizedBox(height: BttSpacing.s16),
                _row(
                  index: 1,
                  icon: Icons.exit_to_app_rounded,
                  label: 'Leave Jam',
                  sub: 'Pause here and stop following',
                  onTap: service.stopJam,
                ),
              ] else if (service.jamHosting) ...[
                const BtEyebrow('Jam is on · sync checker'),
                const SizedBox(height: BttSpacing.s8),
                for (var i = 0; i < service.jamPeers.length; i++) ...[
                  _row(
                    index: i,
                    icon: service.jamPeers[i].isJoined
                        ? Icons.waves_rounded
                        : Icons.phone_android_rounded,
                    label: service.jamPeers[i].name,
                    sub: service.jamPeers[i].label,
                    active: service.jamPeers[i].isJoined &&
                        service.jamPeers[i].driftMs != null &&
                        service.jamPeers[i].driftMs!.abs() <= jamInSyncMs,
                    onTap: service.jamPeers[i].phase ==
                            JamPeerPhase.needsNextFile
                        ? () => unawaited(
                            service.jamSendNextTo(service.jamPeers[i].peerId))
                        : null,
                  ),
                  if (service.jamPeers[i].phase ==
                      JamPeerPhase.needsNextFile)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 9),
                      child: Text(
                        'Tap ${service.jamPeers[i].name} to send the next song now.',
                        style: TextStyle(
                            color: BttColors.textSecondary, fontSize: 12),
                      ),
                    ),
                ],
                const SizedBox(height: BttSpacing.s8),
                _row(
                  index: 1,
                  icon: Icons.exit_to_app_rounded,
                  label: 'Exit Jam',
                  sub: 'Pause the other phones, keep playing here',
                  onTap: service.stopJam,
                ),
              ] else ...[
                const BtEyebrow('Pick phones to join'),
                const SizedBox(height: BttSpacing.s8),
                if (peers.isEmpty)
                  Text(
                    service.configured
                        ? 'No connected phone yet. Open BTmus on the '
                            'other phone on the same Wi-Fi, with the '
                            'same Connect ID.'
                        : 'Set up BT Connect first: create your ID '
                            'here and enter the same ID on the other '
                            'phone.',
                    style: TextStyle(
                        color: BttColors.textSecondary,
                        fontSize: 13.5,
                        height: 1.45),
                  )
                else ...[
                  for (var i = 0; i < peers.length; i++)
                    _row(
                      index: i,
                      icon: Icons.phone_android_rounded,
                      label: peers[i].name,
                      sub: !peers[i].caps.contains(connectCapJam)
                          ? 'Update BTmus there to 4.3 to Jam'
                          : _picked.contains(peers[i].deviceId)
                              ? 'Will join'
                              : 'Tap to include',
                      active: _picked.contains(peers[i].deviceId),
                      onTap: !peers[i].caps.contains(connectCapJam) ||
                              _starting
                          ? null
                          : () => setState(() {
                                if (!_picked.remove(peers[i].deviceId)) {
                                  _picked.add(peers[i].deviceId);
                                }
                              }),
                    ),
                  const SizedBox(height: BttSpacing.s8),
                  _row(
                    index: 0,
                    icon: Icons.play_arrow_rounded,
                    label: _starting ? 'Starting Jam' : 'Start Jam',
                    sub: _picked.isEmpty
                        ? 'Play a song here, pick at least one phone'
                        : 'Everyone starts this song together',
                    onTap: _picked.isEmpty || _starting
                        ? null
                        : () => unawaited(_start()),
                  ),
                  for (final p in service.jamPeers)
                    if (p.phase == JamPeerPhase.notJoined)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(p.label,
                            style: TextStyle(
                                color: BttColors.gold, fontSize: 12.5)),
                      ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(_error!,
                          style: TextStyle(
                              color: BttColors.gold, fontSize: 12.5)),
                    ),
                ],
                const SizedBox(height: BttSpacing.s16),
                Text(
                  'A phone that does not have the song receives it '
                  'first — accept the transfer there. Drift is the '
                  'real measured difference between the phones; '
                  'correction is an ordinary seek on the drifting '
                  'phone. Nothing is invented.',
                  style: TextStyle(
                      color: BttColors.textMuted,
                      fontSize: 12.5,
                      height: 1.45),
                ),
                const SizedBox(height: BttSpacing.s16),
                _row(
                  index: 2,
                  icon: Icons.cast_connected_rounded,
                  label: 'BT Connect',
                  sub: 'Play this song on one phone instead',
                  onTap: () =>
                      unawaited(showBtConnectSendSheet(context, service)),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}
