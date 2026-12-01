import 'dart:io' show Platform;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';

/// État réseau à un instant donné.
///
/// Distingue deux notions volontairement séparées :
///  - [connectionType] : par où passe Internet *maintenant* (WiFi ou mobile) ;
///  - [cellularTech] / [simOperator] : la techno et l'opérateur de la **SIM**,
///    lisibles même quand Internet passe par le WiFi.
class NetworkStatus {
  /// 'WiFi', 'Mobile', 'Ethernet', 'Aucune', 'Web' ou 'Inconnu'.
  final String connectionType;

  /// Techno radio mobile : '2G'/'3G'/'4G'/'5G', ou null si indisponible.
  final String? cellularTech;

  /// Nom de l'opérateur SIM (Android). null/n.d. sur iOS 16+ ou sans SIM.
  final String? simOperator;

  /// Emplacement 0-indexé de l'abonnement data actif sur Android.
  final int? dataSimSlot;

  /// Nombre d'abonnements SIM actifs sur Android.
  final int simCount;

  // ── Métriques de signal (Android ; null = non mesuré) ──
  // Le couple générique dbm/level couvre toutes les technos ; les métriques
  // typées LTE/NR ne sont renseignées que si l'appareil les expose.

  /// Puissance générique toutes technos (dBm).
  final int? signalDbm;

  /// Niveau générique 0 (nul) à 4 (excellent).
  final int? signalLevel;

  /// RSRP LTE/4G (dBm) — cellule qui sert les données.
  final int? signalRsrp;

  /// RSRQ LTE/4G (dB).
  final int? signalRsrq;

  /// SS-RSRP 5G SA (dBm). En 5G NSA l'ancre reste LTE : ce champ reste null
  /// et [signalRsrp] porte le signal de l'ancre, c'est attendu.
  final int? signalNrRsrp;

  /// SS-RSRQ 5G SA (dB).
  final int? signalNrRsrq;

  /// RSSI du point d'accès Wi-Fi associé (dBm). Renseigné seulement si
  /// Internet passe par le Wi-Fi.
  final int? wifiRssi;

  /// Norme du réseau Wi-Fi associé (« Wi-Fi 4 » … « Wi-Fi 7 »). Renseignée
  /// seulement si Internet passe par le Wi-Fi et que l'appareil divulgue la
  /// norme ; les réseaux anciens (b/g) restent null.
  final String? wifiStandard;

  /// Nom du réseau Wi-Fi (SSID)associé au test, si Internet passe par le
  /// Wi-Fi et que l'appareil le divulgue (Android exige la localisation
  /// précise + services de position actifs). null sinon.
  final String? wifiSsid;

  /// Vrai si le Wi-Fi ET les données mobiles sont actifs en même temps.
  /// Dans ce cas l'app doit demander à l'utilisateur laquelle utiliser.
  final bool bothActive;

  /// Interface qui porte réellement Internet : 'wifi', 'mobile', 'ethernet'
  /// ou null si indéterminée.
  final String? activeInterface;

  const NetworkStatus({
    required this.connectionType,
    this.cellularTech,
    this.simOperator,
    this.dataSimSlot,
    this.simCount = 0,
    this.signalDbm,
    this.signalLevel,
    this.signalRsrp,
    this.signalRsrq,
    this.signalNrRsrp,
    this.signalNrRsrq,
    this.wifiRssi,
    this.wifiStandard,
    this.wifiSsid,
    this.bothActive = false,
    this.activeInterface,
  });

  bool get isWifi => connectionType == 'WiFi';

  /// Badge réseau affiché et stocké : 'WiFi' en WiFi, sinon la techno mobile.
  String get networkBadge =>
      isWifi ? 'WiFi' : (cellularTech ?? connectionType);

  @override
  String toString() =>
      'NetworkStatus($connectionType, tech=$cellularTech, sim=$simOperator, '
      'slot=$dataSimSlot/$simCount, dbm=$signalDbm, rsrp=$signalRsrp, '
      'rsrq=$signalRsrq, nrRsrp=$signalNrRsrp, nrRsrq=$signalNrRsrq, '
      'wifiRssi=$wifiRssi, wifiStandard=$wifiStandard, wifiSsid=$wifiSsid, '
      'bothActive=$bothActive, active=$activeInterface)';
}

/// Interfaces réseau actives à un instant donné.
///
/// Contrairement à [NetworkStatus.connectionType] (une seule valeur), cette
/// vue expose le fait que Wi-Fi et données mobiles peuvent être actifs
/// simultanément — cas où l'utilisateur doit choisir la connexion du test.
class NetworkInterfaces {
  final bool wifi;
  final bool mobile;

  /// 'wifi', 'mobile', 'ethernet' ou null si indéterminée.
  final String? active;

  const NetworkInterfaces({
    this.wifi = false,
    this.mobile = false,
    this.active,
  });

  /// Wi-Fi et données mobiles actifs en même temps : choix obligatoire.
  bool get bothActive => wifi && mobile;
}

/// Service d'information réseau : type de connexion (connectivity_plus) +
/// opérateur SIM et techno radio (canal natif [_channel]).
class NetworkInfoService {
  final logger = Logger();
  final Connectivity _connectivity = Connectivity();

  static const MethodChannel _channel = MethodChannel('com.yele/telephony');

  // Repli MCC/MNC → nom d'opérateur, utilisé uniquement quand le nom natif est
  // vide. Le nom fourni par le système reste la source principale. Limité au
  // Burkina Faso (pays de déploiement) pour éviter des libellés erronés.
  static const Map<String, String> operatorsByMccMnc = {
    '61301': 'Moov Africa BF', // ONATEL/Telmob — décision produit 05/11
    '61302': 'Orange Burkina Faso',
    '61303': 'Telecel Faso',
  };

  /// Récupère l'état réseau complet.
  Future<NetworkStatus> getStatus() async {
    if (kIsWeb) {
      return const NetworkStatus(connectionType: 'Web');
    }

    final interfaces = await getInterfaces();
    final connectionType = _connectionTypeFrom(interfaces);

    String? wifiSsid; // alimenté depuis le canal natif ci-dessous

    String? cellularTech;
    String? simOperator;
    int? dataSimSlot;
    var simCount = 0;
    int? signalDbm;
    int? signalLevel;
    int? signalRsrp;
    int? signalRsrq;
    int? signalNrRsrp;
    int? signalNrRsrq;
    int? wifiRssi;
    String? wifiStandard; // norme du Wi-Fi associé (Wi-Fi 4…7), null en SIM

    // Sur Android, on s'assure d'avoir la permission avant de lire.
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>('requestPhonePermission');
      } catch (_) {
        // Permission non demandable : lecture en mode dégradé.
      }
    }

    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('getTelephony');
      if (info != null) {
        cellularTech = (info['cellularTech'] as String?)?.trim();
        if (cellularTech != null && cellularTech.isEmpty) cellularTech = null;

        // Règle produit (retour B1 personnes) : le nom affiché vient
        // D'ABORD de la table MCC/MNC (noms canoniques ARCEP, ex. 61301 →
        // « Moov Africa BF », jamais le code brut « 613 01 ») ; le nom
        // natif du téléphone (parfois abrégé : « Orange BF ») n'est utilisé
        // qu'en repli si la table ne connaît pas l'opérateur.
        final rawOperator = (info['simOperator'] as String?)?.trim();
        final simOperatorCanonique =
            _operatorFromMccMnc(info['mccMnc'] as String?);
        if (simOperatorCanonique != null && simOperatorCanonique.isNotEmpty) {
          simOperator = simOperatorCanonique;
        } else if (rawOperator != null && rawOperator.isNotEmpty) {
          simOperator = rawOperator;
        }
        dataSimSlot = (info['dataSimSlot'] as num?)?.toInt();
        simCount = (info['simCount'] as num?)?.toInt() ?? 0;

        // Métriques de signal : absentes du canal natif = non mesurées.
        int? readSignal(String key) {
          final v = info[key];
          return v is int ? v : (v is num ? v.toInt() : null);
        }

        signalDbm = readSignal('signalDbm');
        signalLevel = readSignal('signalLevel');
        signalRsrp = readSignal('signalRsrp');
        signalRsrq = readSignal('signalRsrq');
        signalNrRsrp = readSignal('signalNrRsrp');
        signalNrRsrq = readSignal('signalNrRsrq');
        wifiRssi = readSignal('wifiRssi');
        // Norme du Wi-Fi associé (« Wi-Fi 4 »…) : le natif ne la fournit
        // qu'en Wi-Fi actif, jamais en chaîne vide.
        final std = (info['wifiStandard'] as String?)?.trim();
        if (std != null && std.isNotEmpty) wifiStandard = std;
        // SSID du Wi-Fi associé : le natif ne le fournit qu'en Wi-Fi actif,
        // jamais « <unknown ssid> » ni entre guillemets.
        if (connectionType == 'WiFi') {
          final ssid = (info['wifiSsid'] as String?)?.trim();
          if (ssid != null && ssid.isNotEmpty && ssid != '<unknown ssid>') {
            wifiSsid = ssid;
          }
        }
      }
    } on MissingPluginException {
      // Canal natif absent (ex. tests) : on reste sur le type de connexion.
    } catch (e) {
      logger.w('Lecture téléphonie échouée: $e');
    }

    final status = NetworkStatus(
      connectionType: connectionType,
      wifiSsid: wifiSsid,
      cellularTech: cellularTech,
      simOperator: simOperator,
      dataSimSlot: dataSimSlot,
      simCount: simCount,
      signalDbm: signalDbm,
      signalLevel: signalLevel,
      signalRsrp: signalRsrp,
      signalRsrq: signalRsrq,
      signalNrRsrp: signalNrRsrp,
      signalNrRsrq: signalNrRsrq,
      wifiRssi: wifiRssi,
      wifiStandard: wifiStandard,
      bothActive: interfaces.bothActive,
      activeInterface: interfaces.active,
    );
    logger.i('📶 $status');
    return status;
  }

  /// Détecte les interfaces actives : Wi-Fi, données mobiles, et celle qui
  /// porte Internet. S'appuie sur le canal natif Android ; sur les autres
  /// plateformes (et si le canal manque), repli sur connectivity_plus.
  Future<NetworkInterfaces> getInterfaces() async {
    if (kIsWeb) return const NetworkInterfaces();

    if (Platform.isAndroid) {
      try {
        final info = await _channel
            .invokeMapMethod<String, dynamic>('getNetworkInterfaces');
        if (info != null) {
          return NetworkInterfaces(
            wifi: info['wifi'] == true,
            mobile: info['mobile'] == true,
            active: (info['active'] as String?)?.trim(),
          );
        }
      } on MissingPluginException {
        // Canal absent (tests) : repli ci-dessous.
      } catch (e) {
        logger.w('Lecture interfaces échouée: $e');
      }
    }

    try {
      final results = await _connectivity.checkConnectivity();
      final wifi = results.contains(ConnectivityResult.wifi);
      final mobile = results.contains(ConnectivityResult.mobile);
      final ethernet = results.contains(ConnectivityResult.ethernet);
      // connectivity_plus ne dit pas laquelle est prioritaire : quand les
      // deux sont présentes, on laisse `active` indéterminée pour forcer le
      // choix de l'utilisateur au lancement du test.
      final active = ethernet
          ? 'ethernet'
          : (results.contains(ConnectivityResult.none)
              ? 'none'
              : (wifi && !mobile
                  ? 'wifi'
                  : (mobile && !wifi ? 'mobile' : null)));
      return NetworkInterfaces(wifi: wifi, mobile: mobile, active: active);
    } catch (e) {
      logger.e('Erreur détection connexion: $e');
      return const NetworkInterfaces();
    }
  }

  /// Force les requêtes du processus à sortir par l'interface [kind]
  /// ('wifi' ou 'mobile') pendant un test. Retourne false si le routage n'a
  /// pas pu être appliqué — l'appelant doit alors prévenir l'utilisateur.
  Future<bool> bindProcessTo(String kind) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final ok = await _channel
          .invokeMethod<bool>('bindTestNetwork', {'kind': kind});
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } catch (e) {
      logger.w('Routage réseau impossible ($kind): $e');
      return false;
    }
  }

  /// Libère le routage forcé et revient au réseau par défaut du système.
  /// À appeler dans tous les cas après le test (succès comme échec).
  Future<void> unbindProcess() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('unbindTestNetwork');
    } on MissingPluginException {
      // Canal absent : rien à libérer.
    } catch (e) {
      logger.w('Libération du routage échouée: $e');
    }
  }

  String _connectionTypeFrom(NetworkInterfaces interfaces) {
    switch (interfaces.active) {
      case 'wifi':
        return 'WiFi';
      case 'mobile':
        return 'Mobile';
      case 'ethernet':
        return 'Ethernet';
      case 'none':
        return 'Aucune';
    }
    // Interface indéterminée (ex. les deux actives) : on garde l'ancien
    // comportement d'affichage, le choix réel se fait au lancement du test.
    if (interfaces.wifi) return 'WiFi';
    if (interfaces.mobile) return 'Mobile';
    return 'Inconnu';
  }

  String? _operatorFromMccMnc(String? mccMnc) {
    if (mccMnc == null || mccMnc.isEmpty) return null;
    // Normalisation : le natif peut renvoyer des séparateurs
    // (« 613 01 ») — on comparaison sur les chiffres seuls.
    final digits = mccMnc.replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) return null;
    return operatorsByMccMnc[digits];
  }

  // ── Compatibilité : anciens appels ponctuels ────────────────────────────────

  /// Badge réseau (WiFi / 4G / …). Conserve l'ancienne signature.
  Future<String?> getNetworkType() async => (await getStatus()).networkBadge;
}
