// BT Connect + Jam sheets for the player options menu (4.3, Ahmed
// item 6). Kept in their own file so the player-options container can
// be redesigned by another lane without touching this logic: the
// player only adds two rows that call [showBtConnectSendSheet] and
// [showJamSheet].
//
// BT oily spirit: every action is its own oily pill button (BtOilButton
// menu specs), ivory text/symbols only, real drawn Material icons, no
// emoji or unicode glyphs. States are honest: connecting /
// transferring / playing / failed with the real error text, per-phone
// drift in ms, never a fake "in sync".
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app/theme/btt_theme.dart';
import '../../app/widgets/bt_controls_family.dart';
import 'btshare_peer.dart';
import 'btshare_wordmark.dart';
import 'connect_service.dart';
import 'jam.dart';

const _ivory = Color(0xFFFAF9F5);
const _specs = [
  BtOilSpec.menuBlue,
  BtOilSpec.menuRed,
  BtOilSpec.menuBright,
  BtOilSpec.menuDeep,
  BtOilSpec.menuSoftRed,
];

Widget _oilRow({
  required int index,
  required IconData icon,
  required String label,
  Widget? labelWidget,
  String? sub,
  required VoidCallback? onTap,
  bool active = false,
}) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 9),
    child: BtOilButton(
      spec: _specs[index % _specs.length],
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
            Icon(icon, color: _ivory, size: 20),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  labelWidget ??
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: _ivory,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                  if (sub != null)
                    Text(
                      sub,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _ivory.withValues(alpha: 0.8),
                        fontSize: 11.5,
                      ),
                    ),
                ],
              ),
            ),
            Icon(
              active
                  ? Icons.check_circle_rounded
                  : Icons.chevron_right_rounded,
              color: _ivory.withValues(alpha: 0.9),
              size: 20,
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _sheetShell(BuildContext context, String title, String subtitle,
    List<Widget> children) {
  return Padding(
    padding: EdgeInsets.fromLTRB(
        16, 0, 16, 16 + MediaQuery.paddingOf(context).bottom),
    child: Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF6D172A), Color(0xFF052138)],
        ),
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: _ivory.withValues(alpha: 0.10)),
      ),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 5,
                decoration: BoxDecoration(
                  color: _ivory.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              title,
              style: TextStyle(
                color: BttColors.textPrimary,
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: TextStyle(
                color: BttColors.textSecondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            ...children,
          ],
        ),
      ),
    ),
  );
}

String _noPeersText(ConnectService service) {
  if (!service.configured) {
    return 'Set up BT Connect first: open Connect, create your ID, '
        'and enter the same ID on the other phone.';
  }
  if (!service.running) {
    return service.status ??
        'Connect is starting. Both phones must be on the same Wi-Fi.';
  }
  return 'No connected phone yet. Open BTmus on the other phone on '
      'the same Wi-Fi, with the same Connect ID.';
}

/// BT Connect (item 6A): pick a connected phone, the playing song
/// plays there from the same position (file transferred first if that
/// phone lacks it). This phone keeps playing too.
Future<void> showBtConnectSendSheet(
    BuildContext context, ConnectService service) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetContext) => _BtConnectSendSheet(service: service),
  );
}

class _BtConnectSendSheet extends StatefulWidget {
  const _BtConnectSendSheet({required this.service});
  final ConnectService service;

  @override
  State<_BtConnectSendSheet> createState() => _BtConnectSendSheetState();
}

class _BtConnectSendSheetState extends State<_BtConnectSendSheet> {
  final BtshareService _btshare = BtshareService();
  String? _busyPeerId;
  String? _stateLine;
  bool _failed = false;

  ConnectService get service => widget.service;

  @override
  void initState() {
    super.initState();
    unawaited(_btshare.load());
  }

  Future<void> _sendToBtshare(BtsharePeer peer) async {
    if (_busyPeerId != null) return;
    final track = service.currentTrackForShare;
    if (track == null) {
      setState(() {
        _failed = true;
        _stateLine = 'Play a song first, then send it to BTshare.';
      });
      return;
    }
    setState(() {
      _busyPeerId = peer.id;
      _failed = false;
      _stateLine = 'Sending "${track.title}" to BTshare';
    });
    try {
      final file = File(track.localFilePath);
      final saved =
          await _btshare.sendFile(peer, file, file.uri.pathSegments.last);
      if (!mounted) return;
      setState(() {
        _busyPeerId = null;
        _failed = saved == 0;
        _stateLine = saved > 0
            ? 'Sent to BTshare. It receives the file; it does not play it.'
            : 'BTshare saved nothing.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyPeerId = null;
        _failed = true;
        _stateLine = '$e';
      });
    }
  }

  Future<void> _send(String peerId) async {
    if (_busyPeerId != null) return;
    setState(() {
      _busyPeerId = peerId;
      _failed = false;
      _stateLine = 'Connecting';
    });
    final result = await service.sendCurrentTrackToPeer(
      peerId,
      onState: (state) {
        if (mounted) setState(() => _stateLine = state);
      },
    );
    if (!mounted) return;
    setState(() {
      _busyPeerId = null;
      _failed = !result.ok;
      _stateLine = result.message;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([service, _btshare]),
      builder: (context, _) {
        final peers = service.peers;
        return _sheetShell(
          context,
          'BT Connect',
          'Play this song on another phone, from the same moment. '
              'If that phone does not have the song, it is sent first '
              '(accept it there). This phone keeps playing too. '
              'Same Wi-Fi only.',
          [
            if (peers.isEmpty && _btshare.peers.isEmpty)
              Text(
                _noPeersText(service),
                style: TextStyle(
                    color: BttColors.textSecondary,
                    fontSize: 13.5,
                    height: 1.45),
              )
            else
              for (var i = 0; i < peers.length; i++)
                _oilRow(
                  index: i,
                  icon: Icons.phone_android_rounded,
                  label: peers[i].name,
                  sub: peers[i].caps.contains(connectCapJam)
                      ? 'Play this song there'
                      : 'Older BTmus — position will be approximate',
                  onTap: _busyPeerId == null
                      ? () => unawaited(_send(peers[i].deviceId))
                      : null,
                ),
            for (final peer in _btshare.peers)
              _oilRow(
                index: 3,
                icon: Icons.share_rounded,
                label: 'BTshare',
                labelWidget: const BtshareWordmark(
                    height: 19, color: _ivory),
                sub: 'Send this song file there — BTshare receives '
                    'files, it does not play or Jam',
                onTap: _busyPeerId == null
                    ? () => unawaited(_sendToBtshare(peer))
                    : null,
              ),
            if (_stateLine != null) ...[
              const SizedBox(height: 4),
              Row(
                children: [
                  Icon(
                    _busyPeerId != null
                        ? Icons.sync_rounded
                        : _failed
                            ? Icons.error_outline_rounded
                            : Icons.check_circle_rounded,
                    size: 18,
                    color: _failed ? BttColors.gold : BttColors.success,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _stateLine!,
                      style: TextStyle(
                          color: BttColors.textPrimary, fontSize: 13.5),
                    ),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

/// Jam (item 6B): pick which connected phones join, start, watch real
/// per-phone sync, exit. Also the guest surface: "In Jam with X" and
/// Leave, reachable from the player options on the joined phone.
Future<void> showJamSheet(BuildContext context, ConnectService service) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetContext) => _JamSheet(service: service),
  );
}

class _JamSheet extends StatefulWidget {
  const _JamSheet({required this.service});
  final ConnectService service;

  @override
  State<_JamSheet> createState() => _JamSheetState();
}

class _JamSheetState extends State<_JamSheet> {
  final BtshareService _btshare = BtshareService();
  final Set<String> _picked = {};
  bool _starting = false;
  String? _error;

  ConnectService get service => widget.service;

  @override
  void initState() {
    super.initState();
    unawaited(_btshare.load(checkPresence: false));
  }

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
      if (!ok) {
        _error = 'No phone could join. See the reason under each phone.';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([service, _btshare]),
      builder: (context, _) {
        if (service.jamGuest) {
          return _sheetShell(
            context,
            'Jam',
            'In Jam with ${service.jamGuestHostName}. That phone '
                'controls play, pause, seek and next song here. '
                'Pausing here will be overridden — leave the Jam to '
                'take back control.',
            [
              _oilRow(
                index: 1,
                icon: Icons.exit_to_app_rounded,
                label: 'Leave Jam',
                sub: 'Pause here and stop following',
                onTap: () {
                  service.stopJam();
                  Navigator.of(context).pop();
                },
              ),
            ],
          );
        }
        if (service.jamHosting) {
          final peers = service.jamPeers;
          return _sheetShell(
            context,
            'Jam is on',
            'Every joined phone plays with this one. Play, pause, '
                'seek and next song here move everyone. Exiting '
                'pauses the other phones; this phone keeps playing.',
            [
              for (var i = 0; i < peers.length; i++) ...[
                _oilRow(
                  index: i,
                  icon: peers[i].isJoined
                      ? Icons.waves_rounded
                      : Icons.phone_android_rounded,
                  label: peers[i].name,
                  sub: peers[i].label,
                  active: peers[i].isJoined &&
                      peers[i].driftMs != null &&
                      peers[i].driftMs!.abs() <= jamInSyncMs,
                  onTap: peers[i].phase == JamPeerPhase.needsNextFile
                      ? () => unawaited(
                          service.jamSendNextTo(peers[i].peerId))
                      : null,
                ),
                if (peers[i].phase == JamPeerPhase.needsNextFile)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 9),
                    child: Text(
                      'Tap ${peers[i].name} to send the next song now.',
                      style: TextStyle(
                          color: BttColors.textSecondary, fontSize: 12),
                    ),
                  ),
              ],
              const SizedBox(height: 4),
              _oilRow(
                index: 1,
                icon: Icons.exit_to_app_rounded,
                label: 'Exit Jam',
                sub: 'Pause the other phones, keep playing here',
                onTap: () {
                  service.stopJam();
                  Navigator.of(context).pop();
                },
              ),
            ],
          );
        }
        final peers = service.peers;
        return _sheetShell(
          context,
          'Jam',
          'Pick the phones that join, then start. Everyone plays the '
              'same song at the same moment, through the whole queue, '
              'until you pause or exit. Same Wi-Fi only.',
          [
            if (peers.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  _noPeersText(service),
                  style: TextStyle(
                      color: BttColors.textSecondary,
                      fontSize: 13.5,
                      height: 1.45),
                ),
              ),
            if (peers.isNotEmpty || _btshare.peers.isNotEmpty) ...[
              for (var i = 0; i < peers.length; i++)
                _oilRow(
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
              for (final peer in _btshare.peers)
                _oilRow(
                  index: 3,
                  icon: Icons.share_rounded,
                  label: 'BTshare',
                labelWidget: const BtshareWordmark(
                    height: 19, color: _ivory),
                  sub: 'In your BT ecosystem — receives files from '
                      'BT Connect, cannot Jam',
                  onTap: null,
                ),
              const SizedBox(height: 4),
              _oilRow(
                index: 0,
                icon: Icons.play_arrow_rounded,
                label: _starting ? 'Starting Jam' : 'Start Jam',
                sub: _picked.isEmpty
                    ? 'Pick at least one phone'
                    : '${_picked.length} ${_picked.length == 1 ? 'phone' : 'phones'} will join this song',
                onTap: _picked.isEmpty || _starting
                    ? null
                    : () => unawaited(_start()),
              ),
              // Per-phone failure reasons from a failed start.
              for (final p in service.jamPeers)
                if (p.phase == JamPeerPhase.notJoined)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      p.label,
                      style: TextStyle(
                          color: BttColors.gold, fontSize: 12.5),
                    ),
                  ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    _error!,
                    style:
                        TextStyle(color: BttColors.gold, fontSize: 12.5),
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}
