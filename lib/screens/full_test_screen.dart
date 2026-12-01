import 'dart:math' as math;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:webview_flutter/webview_flutter.dart';

import '../constants/config.dart';
import '../models/test_selection.dart';
import '../services/browsing_test_service.dart';
import '../services/device_info_service.dart';
import '../services/location_service.dart';
import '../services/network_info_service.dart';
import '../services/settings_service.dart';
import '../services/speed_test_api_service.dart';
import '../services/streaming_backend_setting.dart';
import '../services/streaming_test_service.dart';
import '../theme/yele_theme.dart';
import '../widgets/streaming_table.dart';
import '../widgets/yele_scaffold.dart';
import 'score_screen.dart';

/// Écran de test (complet / débit / navigation / streaming).
/// La jauge mesure le débit ; pendant le streaming la vidéo s'affiche, et
/// pendant la navigation les pages web s'affichent réellement (WebView).
class FullTestScreen extends StatefulWidget {
  final TestSelection selection;
  final String title;
  final String route;
  final String launchLabel; // texte au centre de la jauge
  const FullTestScreen({
    super.key,
    this.selection = const TestSelection.all(),
    this.title = 'Test complet',
    this.route = '/full',
    this.launchLabel = 'LANCER LE\nTEST COMPLET',
  });

  @override
  State<FullTestScreen> createState() => _FullTestScreenState();
}

enum _Stage { idle, running }

class _FullTestScreenState extends State<FullTestScreen>
    with SingleTickerProviderStateMixin {
  final _api = SpeedTestApiService();
  final _location = LocationService();
  final _device = DeviceInfoService();
  final _net = NetworkInfoService();

  /// Pilote l'animation de la jauge : à chaque image, l'aiguille et le chiffre
  /// se rapprochent de leur cible. Un tween relancé à chaque mesure ne
  /// convenait pas — les mesures arrivent plus vite qu'il ne se termine, si
  /// bien qu'il repartait sans cesse de zéro et n'atteignait jamais sa cible.
  late final Ticker _ticker;

  /// Fraction de l'arc : `_arc` est ce qu'on affiche, `_arcTarget` ce qu'on vise.
  double _arc = 0;
  double _arcTarget = 0;

  /// Idem pour le chiffre au centre, qui doit défiler et non sauter.
  double _coreValue = 0;
  double _coreTarget = 0;

  _Stage _stage = _Stage.idle;
  String _phaseLabel = '';

  /// Motif lisible du dernier échec de test (null = aucun échec).
  ///
  /// Un échec ne doit jamais être silencieux : ce message est affiché dans
  /// une carte dédiée avec des actions (relancer, historique, carte…).
  String? _error;

  /// Interface imposée pendant le test ('wifi'/'mobile'), null = aucune.
  /// Renseignée uniquement quand Wi-Fi et données mobiles sont actifs
  /// ensemble ; libérée dès la fin des mesures.
  String? _forcedNetwork;

  String _metricUnit = 'Mb/s';
  double _phaseProgress = 0; // avancement de la phase en cours (0-1)

  /// ISS-12 — Unité d'affichage choisie dans les réglages (auto/Mb-s/Kb-s).
  final _settings = SettingsService();

  double _download = 0, _upload = 0, _ping = 0;

  /// ISS-12 — Convertit un débit (Mb/s) dans l'unité d'affichage choisie.
  double _displaySpeed(double mbps) =>
      _settings.speedUnit == SpeedUnit.kbps ? mbps * 1000 : mbps;

  /// ISS-12 — Libellé d'unité pour les débits (jamais « ms »).
  String _speedUnitLabel() =>
      _settings.speedUnit == SpeedUnit.kbps ? 'Kb/s' : 'Mb/s';

  /// ISS-12 — Formate un débit selon l'unité choisie (mode auto inclus :
  /// Kb/s sous 1 Mb/s, comme nPerf).
  String _fmtSpeed(double mbps) => _settings.formatSpeed(mbps);

  String _connection = '—'; // WiFi / Mobile (par où passe Internet)
  String _fai = '—'; // FAI de connexion (déduit de l'IP)
  String _mobileNet = '—'; // Réseau mobile SIM : « 4G · Orange »
  String _wifiSsid = '—'; // Nom du réseau Wi-Fi (SSID), n.d. hors Wi-Fi

  StreamingDisplay? _stream; // test de streaming (lecteur YouTube visible)
  BrowsingDisplay? _web; // test de navigation (pages visibles)

  // Tableau des mesures de streaming, rempli qualité par qualité pendant le test.
  List<StreamingQualityResult> _streamRows = const [];
  String? _activeQuality;

  /// Moteur effectif du test (surcharge Réglages → Débogage sinon drapeau
  /// compilé) : le tableau adapte son en-tête et sa ligne « Débit mini requis ».
  late final bool _hlsEngine =
      StreamingBackendSetting().effectiveBackend == 'hls';

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
    _loadContext();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  /// Lissage exponentiel : on comble 12 % de l'écart restant à chaque image,
  /// soit une convergence en ~0,4 s quelle que soit l'ampleur du saut. On ne
  /// reconstruit l'écran que s'il y a réellement du mouvement.
  void _onTick(Duration _) {
    const k = 0.12;
    final arc = _arc + (_arcTarget - _arc) * k;
    final core = _coreValue + (_coreTarget - _coreValue) * k;
    if ((arc - _arc).abs() < 0.0002 && (core - _coreValue).abs() < 0.005) {
      return;
    }
    setState(() {
      _arc = arc;
      _coreValue = core;
    });
  }

  Future<void> _loadContext() async {
    final status = await _net.getStatus();
    final loc = await _location.getCurrentLocation();
    if (!mounted) return;
    setState(() {
      // Règle produit : « Connexion » affiche la techno seule (2G/3G/4G/5G)
      // en données mobiles ; et le FAI (déduit de l'IP du réseau mobile)
      // n'est pas montré pour un test SIM.
      _connection = status.isWifi ? 'WiFi' : (status.cellularTech ?? '—');
      _fai = status.isWifi
          ? (loc?.operator.isNotEmpty == true ? loc!.operator : '—')
          : '—';
      _mobileNet = _formatMobile(status, status.isWifi);
    });
  }

  /// Règle produit : le nom de l'opérateur seul — pas la techno (déjà
  /// affichée par « Connexion »), pas le numéro de SIM. « — » en Wi-Fi et
  /// si le nom n'est pas déterminé (jamais un code brut type « 613 01 »).
  String _formatMobile(NetworkStatus s, bool usingWifi) {
    if (usingWifi) return '—';
    final sim = s.simOperator;
    return (sim != null && sim.isNotEmpty) ? sim : '—';
  }

  /// Fixe la cible ; le Ticker se charge d'y amener l'aiguille.
  void _animateArcTo(double fraction) => _arcTarget = fraction.clamp(0.0, 1.0);

  double _fracFor(double value, double scaleMax) {
    if (value <= 0) return 0;
    if (value <= scaleMax) return value / scaleMax;
    return 1.0;
  }

  /// Garde-fou ISS-09 : ne lance le test que si la localisation est utilisable
  /// (GPS système activé + permission accordée). Retourne false si le test doit
  /// rester bloqué, après avoir montré le dialogue approprié.
  ///
  /// Sur le web (Chrome), il n'y a pas de GPS système : la vérification renvoie
  /// toujours « ok » et le test se lance comme avant (repli IP conservé).
  Future<bool> _ensureGpsAllowed() async {
    final gate = await _location.ensureGpsForTest();
    if (gate == GpsGateResult.ok) return true;

    if (!mounted) return false;

    final gpsOff = gate == GpsGateResult.gpsDisabled;
    final action = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Localisation requise'),
        content: Text(
          gpsOff
              ? 'Le GPS de votre téléphone est désactivé. Activez la localisation '
                    'pour lancer le test de mesure.'
              : 'L\'accès à la localisation est refusé. Autorisez Yélé à accéder '
                    'à votre position pour lancer le test de mesure.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('cancel'),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(gpsOff ? 'settings' : 'app'),
            child: Text(gpsOff ? 'Ouvrir les paramètres' : 'Autoriser'),
          ),
        ],
      ),
    );

    if (action == 'settings') {
      await _location.openLocationSettings();
    } else if (action == 'app') {
      await _location.openAppSettings();
    }
    // Quoi qu'il arrive, on ne démarre pas automatiquement après le retour :
    // l'utilisateur relance le test lui-même une fois le GPS activé.
    return false;
  }

  Future<void> _start() async {
    if (_stage == _Stage.running) return;
    // ISS-09 : blocage du test tant que la localisation n'est pas disponible.
    if (!await _ensureGpsAllowed()) return;

    // Correction 3 : Wi-Fi et données mobiles actifs ensemble → l'utilisateur
    // choisit la connexion du test, puis on force réellement le routage.
    final chosen = await _chooseConnectionIfAmbiguous();
    if (chosen == null) return; // annulé : aucun test lancé
    if (chosen != 'auto') {
      final bound = await _net.bindProcessTo(chosen);
      if (!bound) {
        if (!mounted) return;
        final label = chosen == 'wifi' ? 'Wi-Fi' : 'données mobiles';
        setState(() {
          _error = 'Impossible de forcer la connexion $label. '
              'Désactivez l\'autre réseau (Wi-Fi ou données mobiles), '
              'puis relancez le test.';
        });
        return;
      }
      _forcedNetwork = chosen;
    }

    setState(() {
      _stage = _Stage.running;
      _phaseLabel = 'Initialisation…';
      _error = null;
      _download = _upload = _ping = 0;
      _coreValue = _coreTarget = 0;
      _arc = _arcTarget = 0;
      _phaseProgress = 0;
      _streamRows = const [];
      _activeQuality = null;
      // Un échec précédent peut avoir laissé un lecteur vidéo ou une WebView
      // affiché : on revient à l'écran de test avant de relancer.
      _stream = null;
      _web = null;
    });

    try {
      final gps = await _location.requestGpsPosition();
      final ipLoc = await _location.getCurrentLocation();
      final status = await _net.getStatus();
      // Correction 3 : si l'utilisateur a imposé une interface, c'est elle
      // qui qualifie le test — même si le système en annonce une autre.
      final usingWifi =
          _forcedNetwork == 'wifi' || (_forcedNetwork == null && status.isWifi);
      // Métriques de signal : typées selon la connexion utilisée. En Wi-Fi on
      // ne remonte pas de métriques cellulaires, en données mobiles pas de
      // RSSI Wi-Fi — chaque famille de champs reste cohérente.
      final signalDbm = usingWifi ? null : status.signalDbm;
      final signalRsrp = usingWifi ? null : status.signalRsrp;
      final signalRsrq = usingWifi ? null : status.signalRsrq;
      final signalNrRsrp = usingWifi ? null : status.signalNrRsrp;
      final signalNrRsrq = usingWifi ? null : status.signalNrRsrq;
      final wifiRssi = usingWifi ? status.wifiRssi : null;
      final deviceModel = await _device.getDeviceDisplayName();
      final osVersion = await _device.getOSVersion();

      if (mounted) {
        setState(() {
          // Règle produit : « Connexion » = techno seule en SIM ; FAI
          // affiché uniquement en Wi-Fi (celui du réseau mobile est
          // déduit de l'IP mais non montré, il reste pour le backend).
          _connection = usingWifi ? 'WiFi' : (status.cellularTech ?? '—');
          _fai = usingWifi
              ? (ipLoc?.operator.isNotEmpty == true ? ipLoc!.operator : '—')
              : '—';
          _mobileNet = _formatMobile(status, usingWifi);
          // SSID divulgué par l'appareil uniquement en Wi-Fi ; le cache
          // Android peut renvoyer « <unknown ssid> » si la localisation
          // est éteinte : on n'affiche jamais cette valeur.
          final rawSsid = usingWifi ? (status.wifiSsid ?? '').trim() : '';
          _wifiSsid = (rawSsid.isNotEmpty && rawSsid != '<unknown ssid>')
              ? rawSsid
              : '—';
        });
      }

      // Règle métier : l'opérateur SIM et la techno radio ne sont remontés
      // que pour les tests faits avec la carte SIM. En Wi-Fi, ces champs
      // restent vides, même si une SIM est insérée dans l'appareil.
      final simOperator = usingWifi ? null : status.simOperator;
      final cellularTech = usingWifi ? null : status.cellularTech;

      final result = await _api.runSpeedTest(
        signalDbm: signalDbm,
        signalRsrp: signalRsrp,
        signalRsrq: signalRsrq,
        signalNrRsrp: signalNrRsrp,
        signalNrRsrq: signalNrRsrq,
        wifiRssi: wifiRssi,
        wifiSsid: usingWifi ? status.wifiSsid : null,
        // Ligne « Technologie » (retour produit B1) : norme du Wi-Fi
        // (« Wi-Fi 5 »…, repli « Wi-Fi ») si le test passe par le Wi-Fi,
        // 2G/3G/4G/5G avec une SIM.
        technology: usingWifi
            ? ((status.wifiStandard ?? '').isNotEmpty
                ? status.wifiStandard
                : 'Wi-Fi')
            : status.cellularTech,
        latitude: gps?.latitude ?? ipLoc?.latitude,
        longitude: gps?.longitude ?? ipLoc?.longitude,
        location: ipLoc != null ? '${ipLoc.city}, ${ipLoc.countryName}' : null,
        networkType: usingWifi ? 'WiFi' : (status.cellularTech ?? 'Mobile'),
        operator: ipLoc?.operator,
        simOperator: simOperator,
        cellularTech: cellularTech,
        simSlot: status.simCount > 1 ? status.dataSimSlot : null,
        deviceModel: deviceModel,
        osVersion: osVersion,
        selection: widget.selection,
        onProgress: _onProgress,
        onStreamingController: (c) {
          if (mounted) setState(() => _stream = c);
        },
        onStreamingRows: (rows) {
          if (mounted) setState(() => _streamRows = rows);
        },
        onBrowsingController: (c) {
          if (mounted) setState(() => _web = c);
        },
        // On affiche le bilan AVANT le QoE : pas d'envoi automatique ici.
        autoUpload: false,
      );

      // Le routage forcé ne doit pas survivre au test : on libère dès la fin
      // des mesures, avant d'afficher le bilan.
      await _releaseForcedNetwork();

      if (!mounted) return;
      setState(() {
        _stage = _Stage.idle;
        _phaseLabel = '';
        _coreTarget = _displaySpeed(_download);
        _metricUnit = _speedUnitLabel();
        _phaseProgress = 1;
      });
      _animateArcTo(_fracFor(_download, 100));

      // Bilan d'abord ; le QoE et l'enregistrement se font depuis l'écran Score.
      await Navigator.of(context).push(
        MaterialPageRoute(
            builder: (_) =>
                ScoreScreen(result: result, selection: widget.selection)),
      );
    } catch (e) {
      await _releaseForcedNetwork();
      if (!mounted) return;
      setState(() {
        _stage = _Stage.idle;
        _phaseLabel = '';
        // Aucun échec ne doit rester muet : le motif est traduit et affiché
        // dans une carte avec des actions (voir _errorCard).
        _error = _describeTestError(e);
        _stream = null;
        _web = null;
        _activeQuality = null;
        _phaseProgress = 0;
      });
    }
  }

  /// Correction 3 — Quand Wi-Fi et données mobiles sont actifs ensemble,
  /// demande à l'utilisateur par où doit passer le test.
  ///
  /// Retourne 'wifi', 'mobile', 'auto' (aucune ambiguïté) ou null si
  /// l'utilisateur annule — dans ce cas aucun test n'est lancé.
  Future<String?> _chooseConnectionIfAmbiguous() async {
    // Le routage natif n'existe que sur Android ; ailleurs on ne demande rien.
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return 'auto';
    final interfaces = await _net.getInterfaces();
    if (!interfaces.bothActive) return 'auto';
    if (!mounted) return null;
    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Deux connexions actives'),
        content: const Text(
          'Le Wi-Fi et les données mobiles sont actifs en même temps. '
          'Laquelle doit être utilisée pour ce test ?\n\n'
          'Le résultat sera rattaché à la connexion choisie.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Annuler'),
          ),
          OutlinedButton.icon(
            onPressed: () => Navigator.of(ctx).pop('mobile'),
            icon: const Icon(Icons.signal_cellular_alt),
            label: const Text('Données mobiles'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop('wifi'),
            icon: const Icon(Icons.wifi),
            label: const Text('Wi-Fi'),
          ),
        ],
      ),
    );
    return choice; // null = annulé
  }

  /// Libère le routage forcé et revient au réseau par défaut du système.
  Future<void> _releaseForcedNetwork() async {
    if (_forcedNetwork == null) return;
    _forcedNetwork = null;
    await _net.unbindProcess();
  }

  /// Traduit une exception de test en motif lisible par l'utilisateur.
  ///
  /// Les erreurs réseau viennent de Dio ; le reste (streaming, navigation,
  /// natif) retombe sur un message générique mais explicite.
  String _describeTestError(Object e) {
    if (e is DioException) {
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.transformTimeout:
          return 'Délai dépassé : le serveur de test n\'a pas répondu à temps.';
        case DioExceptionType.connectionError:
          return 'Connexion impossible. Vérifiez votre réseau (Wi-Fi ou données mobiles), puis réessayez.';
        case DioExceptionType.badCertificate:
          return 'Certificat du serveur de test invalide.';
        case DioExceptionType.cancel:
          return 'Test annulé.';
        case DioExceptionType.badResponse:
          final code = e.response?.statusCode;
          if (code != null && code >= 500) {
            return 'Le serveur de test est indisponible (erreur $code). Réessayez dans quelques instants.';
          }
          if (code != null) {
            return 'Le serveur de test a refusé la requête (erreur $code).';
          }
          return 'Réponse invalide du serveur de test.';
        case DioExceptionType.unknown:
          return 'Connexion perdue pendant le test. Vérifiez votre réseau, puis réessayez.';
      }
    }
    return 'Une erreur inattendue a interrompu le test. Vous pouvez le relancer.';
  }

  void _onProgress(SpeedTestProgress p) {
    if (!mounted) return;
    setState(() {
      _phaseLabel = p.message;
      _phaseProgress = p.phaseProgress;
      if (p.downloadSpeed != null) _download = p.downloadSpeed!;
      if (p.uploadSpeed != null) _upload = p.uploadSpeed!;
      if (p.ping != null) _ping = p.ping!;

      switch (p.phase) {
        case SpeedTestPhase.download:
          _metricUnit = _speedUnitLabel();
          _coreTarget = _displaySpeed(_download);
          _animateArcTo(_fracFor(_download, 100));
          break;
        case SpeedTestPhase.ping:
          _metricUnit = 'ms';
          _coreTarget = _ping;
          _animateArcTo(_fracFor(_ping, 500));
          break;
        case SpeedTestPhase.upload:
          _metricUnit = _speedUnitLabel();
          _coreTarget = _displaySpeed(_upload);
          _animateArcTo(_fracFor(_upload, 100));
          break;
        case SpeedTestPhase.streaming:
          // Le service annonce la qualité en cours dans son message
          // (« Lecture en 1080p… ») : on s'en sert pour surligner la colonne.
          _activeQuality =
              RegExp(r'\d{3,4}p').firstMatch(p.message)?.group(0);
          break;
        default:
          break;
      }
    });
  }

  bool get _showVideo => _stream != null;
  bool get _showWeb => _web != null;

  @override
  Widget build(BuildContext context) {
    return YeleScaffold(
      title: widget.title,
      route: widget.route,
      body: Container(
        decoration: const BoxDecoration(gradient: YeleColors.testGradient),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              children: [
                if (_stage == _Stage.running && _phaseLabel.isNotEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 0, 0),
                      child: Text(_phaseLabel.toUpperCase(),
                          style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1,
                              fontSize: 14)),
                    ),
                  ),
                _centerArea(),
                if (_streamRows.isNotEmpty)
                  StreamingTable(
                    qualities: _streamRows,
                    activeLabel: _activeQuality,
                    videoEngine: _hlsEngine ? 'hls' : 'youtube',
                  ),
                _serverBar(),
                _metrics(),
                _bottomInfo(),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _centerArea() {
    if (_error != null) return _errorCard();
    if (_showVideo) return _videoCard();
    if (_showWeb) return _webCard();
    // Tous les écrans de test affichent le bouton START : débit inclus.
    // Sur les tests de débit, la jauge reste visible, mais l'action se
    // lance explicitement depuis le bouton central, pas depuis la jauge.
    if (!widget.selection.speed) return _startButton();
    return _gaugeWithStart();
  }

  /// Carte affichée quand un test échoue : motif lisible + actions.
  ///
  /// Sans elle, un échec ne laissait qu'un message fugace (et invisible,
  /// car rendu seulement pendant `_stage == running`).
  Widget _errorCard() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: YeleColors.warn, width: 2),
        ),
        child: Column(
          children: [
            const Icon(Icons.error_outline, color: YeleColors.warn, size: 42),
            const SizedBox(height: 8),
            const Text('Échec du test',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF2C3650))),
            const SizedBox(height: 6),
            Text(_error ?? '',
                textAlign: TextAlign.center,
                style: const TextStyle(
                    fontSize: 13, color: Color(0xFF4A5568), height: 1.35)),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: _start,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Relancer'),
                ),
                OutlinedButton.icon(
                  onPressed: () =>
                      Navigator.of(context).pushNamed('/history'),
                  icon: const Icon(Icons.history),
                  label: const Text('Historique'),
                ),
                OutlinedButton.icon(
                  onPressed: () =>
                      Navigator.of(context).pushNamed('/coverage'),
                  icon: const Icon(Icons.map_outlined),
                  label: const Text('Carte'),
                ),
                TextButton.icon(
                  onPressed: _showOtherTestSheet,
                  icon: const Icon(Icons.tune),
                  label: const Text('Autre test'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Propose les autres tests et remplace l'écran courant.
  Future<void> _showOtherTestSheet() async {
    final route = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Choisir un autre test',
                    style: TextStyle(
                        fontSize: 15, fontWeight: FontWeight.w800)),
              ),
            ),
            for (final (r, label, icon) in <(String, String, IconData)>[
              ('/full', 'Test complet', Icons.speed),
              ('/speed', 'Speed test', Icons.download),
              ('/streaming', 'Test de streaming', Icons.play_circle_outline),
              ('/browsing', 'Test de navigation', Icons.public),
            ])
              ListTile(
                leading: Icon(icon),
                title: Text(label),
                onTap: () => Navigator.of(ctx).pop(r),
              ),
          ],
        ),
      ),
    );
    if (route == null || !mounted) return;
    // Même test que celui en cours : on relance directement.
    if (route == widget.route) {
      _start();
      return;
    }
    Navigator.of(context).pushReplacementNamed(route);
  }

  Widget _startButton() {
    final running = _stage == _Stage.running;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 60),
      child: Center(
        child: GestureDetector(
          onTap: running ? null : _start,
          child: Container(
            width: 200,
            height: 200,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const RadialGradient(
                center: Alignment(0, -0.3),
                colors: [Color(0xFF3A4636), Color(0xFF1C2419)],
              ),
              border: Border.all(color: YeleColors.testBot, width: 6),
              boxShadow: const [
                BoxShadow(color: Colors.black38, blurRadius: 16, offset: Offset(0, 8)),
              ],
            ),
            alignment: Alignment.center,
            child: running
                ? const CircularProgressIndicator(color: Colors.white)
                : Text(widget.launchLabel,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        fontSize: 18,
                        height: 1.15)),
          ),
        ),
      ),
    );
  }

  /// Lecteur YouTube pendant le test de streaming (16:9, comme nPerf).
  Widget _videoCard() {
    final display = _stream!;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Stack(
            children: [
              Container(color: Colors.black),
              switch (display) {
                NativeStreamingDisplay(:final controller) =>
                  WebViewWidget(controller: controller),
                WebStreamingDisplay(:final viewType) =>
                  HtmlElementView(viewType: viewType),
              },
              _badge('● TEST STREAMING'
                  '${_activeQuality != null ? ' $_activeQuality' : ''}'),
            ],
          ),
        ),
      ),
    );
  }

  Widget _webCard() {
    final display = _web!;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: SizedBox(
          height: 360,
          width: double.infinity,
          child: Stack(
            children: [
              switch (display) {
                NativeBrowsingDisplay(:final controller) =>
                  WebViewWidget(controller: controller),
                // Web : pas de page affichable (sites de référence fermés à
                // l'encadrement) — on montre l'avancement du sondage.
                WebBrowsingDisplay() => _browsingProbeCard(),
              },
              _badge('● TEST NAVIGATION WEB'),
            ],
          ),
        ),
      ),
    );
  }

  /// Carte d'avancement du test de navigation côté web : chaque site est
  /// sondé par requête réseau, on affiche le site en cours et la progression.
  Widget _browsingProbeCard() {
    return Container(
      color: const Color(0xFF10150D),
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SizedBox(
            width: 28,
            height: 28,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: YeleColors.testTop,
            ),
          ),
          const SizedBox(height: 16),
          Text(
            _phaseLabel,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
          const SizedBox(height: 12),
          LinearProgressIndicator(
            value: _phaseProgress.clamp(0.0, 1.0).toDouble(),
            backgroundColor: Colors.white12,
            color: YeleColors.testBot,
            minHeight: 6,
            borderRadius: BorderRadius.circular(3),
          ),
          const SizedBox(height: 10),
          const Text(
            'Mesure du temps de réponse des sites',
            style: TextStyle(color: Colors.white54, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _badge(String text) {
    return Positioned(
      top: 8,
      left: 8,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(text,
            style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w700)),
      ),
    );
  }

  Widget _gaugeWithStart() {
    final idle = _stage == _Stage.idle;
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 8, 0, 4),
      child: SizedBox(
        width: 320,
        height: 320,
        child: Stack(
          alignment: Alignment.center,
          children: [
            CustomPaint(
              size: const Size(320, 320),
              painter: _GaugePainter(_arc),
            ),
            // Bouton START explicite, même pour les tests de débit.
            // Avec la jauge : le bouton est au-dessus de l'image de la jauge
            // pour que l'action soit claire et répétée sur tous les écrans.
            GestureDetector(
              onTap: idle ? _start : null,
              child: Container(
                width: 165,
                height: 165,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const RadialGradient(
                    center: Alignment(0, -0.3),
                    colors: [Color(0xFF3A4636), Color(0xFF1C2419)],
                  ),
                  border: Border.all(
                      color: idle ? YeleColors.testBot : const Color(0xFF5B6B4D),
                      width: 6),
                ),
                alignment: Alignment.center,
                child: _coreContent(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _coreContent() {
    if (_stage == _Stage.idle) {
      return Text(widget.launchLabel,
          textAlign: TextAlign.center,
          style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w800,
              fontSize: 18,
              height: 1.15));
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(_coreValue.toStringAsFixed(_metricUnit == 'ms' ? 0 : 2),
            style: const TextStyle(
                color: Colors.white, fontWeight: FontWeight.w800, fontSize: 34)),
        Text(_metricUnit,
            style: const TextStyle(color: Colors.white70, fontSize: 13)),
        if (_phaseProgress > 0) ...[
          const SizedBox(height: 6),
          Text('${(_phaseProgress * 100).round()} %',
              style: const TextStyle(
                  color: YeleColors.testTop,
                  fontSize: 13,
                  fontWeight: FontWeight.w700)),
        ],
      ],
    );
  }

  Widget _serverBar() {
    return Container(
      color: const Color(0xFFEEF1EE),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          const Icon(Icons.dns_outlined,
              size: 20, color: Color(0xFF5A6B3A)),
          const SizedBox(width: 10),
          Expanded(
            child: Text('Serveur de test : $serverRichLabel',
                style: const TextStyle(color: Color(0xFF33402A), fontSize: 13)),
          ),
        ],
      ),
    );
  }

  Widget _metrics() {
    Widget cell(String label, String displayValue, Color color,
        {double? barFrac}) {
      return Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
          decoration: const BoxDecoration(
            border: Border(right: BorderSide(color: Color(0xFFD7DDCF))),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF33402A),
                      fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              SizedBox(
                  height: 30,
                  child: barFrac == null ? null : _miniBar(barFrac, color)),
              const SizedBox(height: 4),
              Text(displayValue,
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: YeleColors.surface.ink)),
            ],
          ),
        ),
      );
    }

    return Container(
      color: const Color(0xFFEEF1EE),
      child: Row(
        children: [
          cell('▼ Download', _download > 0 ? _fmtSpeed(_download) : '—',
              YeleColors.accent,
              barFrac: _fracFor(_download, 100)),
          cell('▲ Upload', _upload > 0 ? _fmtSpeed(_upload) : '—',
              YeleColors.good,
              barFrac: _fracFor(_upload, 100)),
          cell('↔ Latence',
              _ping > 0 ? '${_ping.toStringAsFixed(0)} ms' : '—',
              YeleColors.muted,
              barFrac: _fracFor(_ping, 500)),
        ],
      ),
    );
  }

  Widget _miniBar(double frac, Color color) {
    return Align(
      alignment: Alignment.bottomLeft,
      child: FractionallySizedBox(
        widthFactor: 1,
        heightFactor: frac > 0 ? (0.25 + 0.75 * frac) : 0.06,
        child: Container(
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.8),
            borderRadius: BorderRadius.circular(3),
          ),
        ),
      ),
    );
  }

  Widget _bottomInfo() {
    Widget c(String label, String value) {
      return Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: YeleColors.surface.line)),
          ),
          child: Column(
            children: [
              Text(label,
                  style: const TextStyle(
                      color: YeleColors.field,
                      fontSize: 13,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(value,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Color(0xFF2C3650), fontSize: 12)),
            ],
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: YeleColors.surface.panel,
        border: Border(top: BorderSide(color: YeleColors.primary, width: 2)),
      ),
      child: Row(
        children: [
          c('Connexion', _connection),
          c('FAI', _fai),
          c('SSID Wi-Fi', _wifiSsid),
          c('Réseau mobile', _mobileNet),
        ],
      ),
    );
  }
}

/// Peint l'arc de la jauge (270°, dégradé cyan→lime) et les graduations.
class _GaugePainter extends CustomPainter {
  final double fraction;
  _GaugePainter(this.fraction);

  static const double _startDeg = 135;
  static const double _sweepDeg = 270;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 30;
    const stroke = 40.0;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final startRad = _startDeg * math.pi / 180;
    final sweepRad = _sweepDeg * math.pi / 180;

    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = const Color(0xFF2B3520).withValues(alpha: 0.55);
    canvas.drawArc(rect, startRad, sweepRad, false, track);

    final tick = Paint()
      ..color = const Color(0xFFC9D97F)
      ..strokeWidth = 2;
    for (int i = 0; i <= 60; i++) {
      final a = (_startDeg + i * (_sweepDeg / 60)) * math.pi / 180;
      final p1 = center + Offset(math.cos(a), math.sin(a)) * (radius - 22);
      final p2 = center + Offset(math.cos(a), math.sin(a)) * (radius - 12);
      canvas.drawLine(p1, p2, tick);
    }

    if (fraction > 0) {
      final arc = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..shader = const SweepGradient(
          startAngle: 0,
          endAngle: math.pi * 2,
          colors: [YeleColors.accent, YeleColors.testBot],
          transform: GradientRotation(_startDeg * math.pi / 180),
        ).createShader(rect);
      canvas.drawArc(rect, startRad, sweepRad * fraction, false, arc);
    }
  }

  @override
  bool shouldRepaint(_GaugePainter old) => old.fraction != fraction;
}
