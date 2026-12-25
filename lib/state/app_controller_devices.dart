part of 'app_controller.dart';

/// Device registry, permissions, SSRF offer-source binding, Tailscale/local IP
/// discovery, Reverse WebSocket & Hub peer management, and settings persistence.
mixin _AppControllerDevicesMixin on _AppControllerBase {
  @override
  DevicePermissions _lookupPermissions(String senderId) {
    return _lookupPermissionsWithHost(senderId, '');
  }

  /// Resolves inbound permissions using BOTH the authenticated transport remote IP
  /// (cannot be spoofed over TCP/Tailscale) and declared senderId. If multiple
  /// paired entries match, takes their strict intersection so a blocked device
  /// cannot bypass permissions by spoofing a new senderId.
  DevicePermissions _lookupPermissionsWithHost(
    String senderId,
    String remoteHost,
  ) {
    final normalizedHost = LinkDropSecurity.normalizeRemoteHost(remoteHost);
    final matches = _devices.where((d) {
      final hostMatch = normalizedHost.isNotEmpty && d.host == normalizedHost;
      final idMatch = senderId.isNotEmpty && d.id == senderId;
      return hostMatch || idMatch;
    }).toList();

    if (matches.isNotEmpty) {
      return matches.fold<DevicePermissions>(
        matches.first.permissions,
        (acc, d) => DevicePermissions(
          allowReceiveFiles:
              acc.allowReceiveFiles && d.permissions.allowReceiveFiles,
          autoAcceptFiles:
              acc.autoAcceptFiles && d.permissions.autoAcceptFiles,
          sendClipboard: acc.sendClipboard && d.permissions.sendClipboard,
          receiveClipboard:
              acc.receiveClipboard && d.permissions.receiveClipboard,
        ),
      );
    }

    // Before any device is paired (or for local loopback testing), allow inbound
    // requests authorized by token. Once devices are paired, reject unknown
    // unpaired peers until they pair first.
    if (_devices.isEmpty || LinkDropSecurity.isLoopbackAddress(normalizedHost)) {
      return const DevicePermissions(
        allowReceiveFiles: true,
        autoAcceptFiles: true,
        sendClipboard: false,
        receiveClipboard: true,
      );
    }
    return const DevicePermissions(
      allowReceiveFiles: false,
      autoAcceptFiles: false,
      sendClipboard: false,
      receiveClipboard: false,
    );
  }

  /// Resolves the authoritative paired peer for direct HTTP file offers so an
  /// offer payload cannot redirect download pulls toward arbitrary internal hosts.
  PeerDevice? _lookupOfferSource(String senderId, String remoteHost) {
    final normalizedHost =
        LinkDropSecurity.normalizeRemoteHost(remoteHost).toLowerCase();
    if (senderId.isNotEmpty && normalizedHost.isNotEmpty) {
      final exact = _devices
          .where(
            (d) =>
                d.id == senderId &&
                LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
                    normalizedHost,
          )
          .firstOrNull;
      if (exact != null) return exact;
    }
    if (normalizedHost.isNotEmpty) {
      final byHost = _devices
          .where(
            (d) =>
                d.host.trim().isNotEmpty &&
                LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
                    normalizedHost,
          )
          .firstOrNull;
      if (byHost != null) return byHost;
    }
    if (senderId.isNotEmpty) {
      final byId = _devices
          .where((d) => d.id == senderId && d.host.trim().isNotEmpty)
          .firstOrNull;
      if (byId != null) return byId;
    }
    return null;
  }

  @override
  bool _isAllowedOfferDownloadEndpoint(String host, int port) {
    final normalized = LinkDropSecurity.normalizeRemoteHost(host).toLowerCase();
    if (normalized.isEmpty || port <= 0 || port > 65535) return false;
    if (settings.hasHub &&
        LinkDropSecurity.normalizeRemoteHost(settings.hubHost).toLowerCase() ==
            normalized &&
        settings.hubPort == port) {
      return true;
    }
    if (_devices.any(
      (d) =>
          d.host.trim().isNotEmpty &&
          LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
              normalized &&
          d.port == port,
    )) {
      return true;
    }
    return _devices.isEmpty && LinkDropSecurity.isLoopbackAddress(normalized);
  }

  Future<void> restartServer() async {
    _serverError = null;
    try {
      await _server?.start(port: settings.port);
    } catch (e) {
      _serverError = e.toString();
    }
    notifyListeners();
  }

  Future<void> refreshLocalIps() async {
    _localIps = await TailscaleDiscovery.detectLocalIps();
    notifyListeners();
  }

  Future<void> refreshAllDevices() async {
    if (_probing) return;
    if (_devices.isEmpty && !settings.hasHub) return;
    _probing = true;
    notifyListeners();
    try {
      if (settings.hasHub) {
        final hubProbe = await _client.probeHub(settings.hubConfig);
        if (hubProbe.ok) {
          _hubLatencyMs = hubProbe.latencyMs;
          _hubError = null;
        } else {
          _hubLatencyMs = null;
          _hubError = hubProbe.error;
        }
      } else {
        _hubLatencyMs = null;
        _hubError = null;
      }

      if (_devices.isNotEmpty) {
        final nextDirectIds = <String>{};
        final updated = await Future.wait(
          _devices.map((d) async {
            final hubOk = isPeerReachableViaHub(d.id);
            final skipDirect = d.host.isEmpty ||
                TailscaleDiscovery.isVirtualTunnelIp(d.host);
            if (!skipDirect) {
              final res = await _client.probe(d);
              final remoteId = res.remoteInfo?['deviceId'] as String?;
              final isSelfLoop =
                  remoteId != null && remoteId == settings.deviceId;
              if (res.online && !isSelfLoop) {
                final remotePlatform = res.remoteInfo?['platform'] as String?;
                final resolvedId =
                    (remoteId != null && remoteId.isNotEmpty) ? remoteId : d.id;
                nextDirectIds.add(resolvedId);
                return d.copyWith(
                  id: resolvedId,
                  platform: d.platform == DevicePlatform.unknown &&
                          remotePlatform != null
                      ? DevicePlatform.fromString(remotePlatform)
                      : d.platform,
                  isOnline: true,
                  isDirectOnline: true,
                  isHubReachable: hubOk,
                  latencyMs: res.latencyMs,
                  lastSeenMs: DateTime.now().millisecondsSinceEpoch,
                );
              }
            }
            final wsOk = isPeerConnectedViaReverseWs(d.id);
            if (wsOk || hubOk) {
              return d.copyWith(
                isOnline: true,
                isDirectOnline: false,
                isHubReachable: hubOk,
                clearLatency: true,
                lastSeenMs: DateTime.now().millisecondsSinceEpoch,
              );
            }
            return d.copyWith(
              isOnline: false,
              isDirectOnline: false,
              isHubReachable: false,
              clearLatency: true,
            );
          }),
        );
        _directOnlinePeerIds
          ..clear()
          ..addAll(nextDirectIds);
        _devices = _sortDevices(updated);
        await _storage.saveDevices(_devices);
        unawaited(_syncNativeQuickPush());
      }
      _syncReverseWsPeers();
    } finally {
      _probing = false;
      notifyListeners();
    }
  }

  void _syncReverseWsPeers() {
    if (_reverseWs == null || _settings == null) return;
    final targets = <PeerDevice>[];
    final seenEndpoints = <String>{};
    if (settings.hasHub) {
      final hubPeer = settings.hubConfig.toHubPeer();
      targets.add(hubPeer);
      seenEndpoints.add('${hubPeer.host.trim().toLowerCase()}:${hubPeer.port}');
    }
    if (_isMobilePlatform) {
      for (final d in _devices) {
        final host = d.host.trim();
        if (host.isNotEmpty &&
            !TailscaleDiscovery.isVirtualTunnelIp(host) &&
            (d.permissions.receiveClipboard || d.permissions.allowReceiveFiles)) {
          final endpointKey = '${host.toLowerCase()}:${d.port}';
          if (seenEndpoints.add(endpointKey)) {
            targets.add(d);
          }
        }
      }
    }
    _reverseWs!.syncPeers(targets);
  }

  void _handlePeerWsConnectionChanged(String peerId, bool connected) {
    if (_isHubPeerId(peerId)) {
      _hubConnected = connected;
      if (connected) {
        _hubError = null;
      } else {
        _hubPeers.clear();
        _devices = _sortDevices(
          _devices.map((d) {
            final stillOnline =
                d.isDirectOnline || isPeerConnectedViaReverseWs(d.id);
            return d.copyWith(
              isHubReachable: false,
              isOnline: stillOnline,
            );
          }).toList(),
        );
        unawaited(_syncNativeQuickPush());
      }
      notifyListeners();
      return;
    }

    final idx = _devices.indexWhere((d) => d.id == peerId);
    if (idx < 0) return;
    final current = _devices[idx];
    final nextOnline = connected || current.isOnline;
    if (connected) {
      final updated = [..._devices];
      updated[idx] = current.copyWith(
        isOnline: true,
        lastSeenMs: DateTime.now().millisecondsSinceEpoch,
      );
      _devices = _sortDevices(updated);
      notifyListeners();
    } else if (nextOnline) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - _lastWsDisconnectRefreshMs >= 10000) {
        _lastWsDisconnectRefreshMs = nowMs;
        unawaited(refreshAllDevices());
      }
    }
  }

  ({List<PeerDevice> devices, bool shouldPersist}) _mergeHubPeers(
    Map<String, HubPeerInfo> nextMap, {
    required int nowMs,
  }) {
    final updated = [..._devices];
    var shouldPersist = false;

    for (var i = 0; i < updated.length; i++) {
      final d = updated[i];
      final hp = nextMap[d.id];
      if (hp != null) {
        final clearBrokenHost = TailscaleDiscovery.isVirtualTunnelIp(d.host);
        if (clearBrokenHost) shouldPersist = true;
        updated[i] = d.copyWith(
          name: d.name.isEmpty || d.name == d.host ? hp.name : d.name,
          host: clearBrokenHost ? '' : d.host,
          isTailscale:
              clearBrokenHost ? false : PeerDevice.isTailscaleIp(d.host),
          platform: d.platform == DevicePlatform.unknown
              ? hp.platform
              : d.platform,
          isOnline: true,
          isHubReachable: true,
          lastSeenMs: nowMs,
        );
      } else if (d.isHubReachable) {
        final stillOnline =
            d.isDirectOnline || isPeerConnectedViaReverseWs(d.id);
        updated[i] = d.copyWith(
          isHubReachable: false,
          isOnline: stillOnline,
        );
      }
    }

    for (final hp in nextMap.values) {
      final exists = updated.any((d) => d.id == hp.id);
      if (!exists) {
        updated.add(
          PeerDevice(
            id: hp.id,
            name: hp.name,
            host: '',
            port: 53320,
            token: '',
            platform: hp.platform,
            permissions: DevicePermissions(
              sendClipboard: settings.autoSendClipboardToHubPeers,
            ),
            isOnline: true,
            isHubReachable: true,
            lastSeenMs: nowMs,
          ),
        );
        shouldPersist = true;
      }
    }

    return (devices: _sortDevices(updated), shouldPersist: shouldPersist);
  }

  void _handleHubPeersChanged(PeerDevice hubPeer, List<HubPeerInfo> peers) {
    if (!_isHubPeerId(hubPeer.id)) return;
    _hubConnected = true;
    _hubError = null;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final nextMap = <String, HubPeerInfo>{};
    for (final p in peers) {
      if (p.id.isEmpty || p.id == settings.deviceId) continue;
      nextMap[p.id] = p;
    }
    _hubPeers
      ..clear()
      ..addAll(nextMap);

    final merged = _mergeHubPeers(nextMap, nowMs: nowMs);
    _devices = merged.devices;
    if (merged.shouldPersist) {
      unawaited(_storage.saveDevices(_devices));
    }
    unawaited(_syncNativeQuickPush());
    notifyListeners();
  }

  /// Exposed for unit tests to verify Hub peer auto-discovery default permissions
  /// via the exact production merge logic.
  List<PeerDevice> simulateHubPeersForTest({
    required AppSettings testSettings,
    List<PeerDevice> existingDevices = const [],
    required List<HubPeerInfo> incomingHubPeers,
  }) {
    _settings = testSettings;
    _devices = [...existingDevices];
    final nextMap = <String, HubPeerInfo>{};
    for (final p in incomingHubPeers) {
      if (p.id.isEmpty || p.id == testSettings.deviceId) continue;
      nextMap[p.id] = p;
    }
    final merged = _mergeHubPeers(
      nextMap,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    _devices = merged.devices;
    return devices;
  }

  @override
  DevicePermissions _resolveReverseWsPermissions(
    PeerDevice tunnelPeer,
    String senderId,
  ) {
    if (_isHubPeerId(tunnelPeer.id)) {
      final match = _devices.where((d) => d.id == senderId).firstOrNull;
      if (match != null) return match.permissions;
      // Authenticated through our private Hub token; allow if hub_peers hasn't
      // finished auto-adding this peer yet.
      return const DevicePermissions();
    }
    return _lookupPermissions(senderId);
  }

  List<PeerDevice> _sortDevices(List<PeerDevice> list) {
    final copy = [...list];
    copy.sort((a, b) {
      if (a.isFavorite != b.isFavorite) return a.isFavorite ? -1 : 1;
      if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return copy;
  }

  Future<void> _handleIncomingPair(PeerDevice peer) async {
    await addOrUpdateDevice(peer, notifyRemote: false);
  }

  Future<void> addOrUpdateDevice(
    PeerDevice device, {
    bool notifyRemote = true,
  }) async {
    if (device.id.isNotEmpty && device.id == settings.deviceId) {
      return;
    }
    final cleanedHost = TailscaleDiscovery.isVirtualTunnelIp(device.host)
        ? ''
        : device.host.trim();
    final idx = _devices.indexWhere(
      (d) =>
          (device.id.isNotEmpty && d.id == device.id) ||
          (cleanedHost.isNotEmpty &&
              d.host == cleanedHost &&
              d.port == device.port),
    );
    final normalized = device.copyWith(
      id: device.id.isNotEmpty
          ? device.id
          : 'peer-${cleanedHost.isNotEmpty ? cleanedHost : device.name}-${device.port}',
      host: cleanedHost,
      isTailscale: PeerDevice.isTailscaleIp(cleanedHost),
      isHubReachable: isPeerReachableViaHub(device.id),
    );
    final next = [..._devices];
    if (idx >= 0) {
      // Preserve user-configured permissions & favorite status on re-pair so a
      // remote device cannot reset its own restrictions via /api/v1/pair.
      next[idx] = normalized.copyWith(
        permissions: _devices[idx].permissions,
        isFavorite: _devices[idx].isFavorite,
      );
    } else {
      next.add(normalized);
    }
    _devices = _sortDevices(next);
    await _storage.saveDevices(_devices);
    unawaited(_syncNativeQuickPush());
    _syncReverseWsPeers();
    notifyListeners();
    if (notifyRemote && normalized.host.isNotEmpty) {
      unawaited(pairBackToDevice(normalized));
    }
    unawaited(refreshAllDevices());
  }

  Future<({bool ok, String? error})> pairBackToDevice(PeerDevice target) async {
    if (target.host.isEmpty ||
        TailscaleDiscovery.isVirtualTunnelIp(target.host)) {
      if (isPeerReachableViaHub(target.id)) {
        return (ok: true, error: null);
      }
      return (
        ok: false,
        error: target.host.isEmpty
            ? '该设备仅通过 Hub 中转，无需手动同步本机地址'
            : '目标地址 ${target.host} 是 VPN 虚拟网卡地址，无法直连；请刷新对方配对码或配置中转 Hub',
      );
    }
    if (!_directOnlinePeerIds.contains(target.id)) {
      final probe = await _client.probe(target);
      final remoteId = probe.remoteInfo?['deviceId'] as String?;
      if (probe.online && remoteId == settings.deviceId) {
        return (
          ok: false,
          error: '地址 ${target.host} 指向本机自身（常见于 Clash 虚拟网卡 172.19.0.1），请改用真实 IP 或中转 Hub',
        );
      }
    }
    await refreshLocalIps();
    if (preferredLocalIp == '127.0.0.1') {
      return (ok: false, error: '未检测到可用的局域网或 Tailscale IP');
    }
    return _client.pairWith(
      target: target,
      selfId: settings.deviceId,
      selfName: settings.deviceName,
      selfHost: preferredLocalIp,
      selfPort: boundPort ?? settings.port,
      selfToken: settings.token,
      selfPlatform: StorageService.currentPlatform(),
    );
  }

  Future<({bool ok, int? latencyMs, String? error})> updateHubConfig(
    HubConfig? config,
  ) async {
    final clear = config == null || !config.isConfigured;
    final next = clear
        ? settings.copyWith(clearHub: true)
        : settings.copyWith(
            hubHost: config.host.trim(),
            hubPort: config.port,
            hubToken: config.token.trim(),
            hubName: config.name.trim().isNotEmpty
                ? config.name.trim()
                : config.host.trim(),
          );
    _settings = next;
    await _storage.saveSettings(next);
    if (clear) {
      _hubConnected = false;
      _hubLatencyMs = null;
      _hubError = null;
      _hubPeers.clear();
      _devices = _sortDevices(
        _devices
            .map(
              (d) => d.copyWith(
                isHubReachable: false,
                isOnline: d.isDirectOnline || isPeerConnectedViaReverseWs(d.id),
              ),
            )
            .toList(),
      );
      _syncReverseWsPeers();
      unawaited(_syncNativeQuickPush());
      notifyListeners();
      return (ok: true, latencyMs: null, error: null);
    }

    _syncReverseWsPeers();
    unawaited(_syncNativeQuickPush());
    notifyListeners();

    final probe = await _client.probeHub(next.hubConfig);
    if (probe.ok) {
      _hubLatencyMs = probe.latencyMs;
      _hubError = null;
      if (probe.hubName != null &&
          probe.hubName!.trim().isNotEmpty &&
          (next.hubName == next.hubHost || next.hubName == 'LinkDrop Hub')) {
        _settings = _settings!.copyWith(hubName: probe.hubName!.trim());
        await _storage.saveSettings(_settings!);
      }
      _reverseWs?.reconnectNow();
    } else {
      _hubLatencyMs = null;
      _hubError = probe.error;
    }
    notifyListeners();
    return (ok: probe.ok, latencyMs: probe.latencyMs, error: probe.error);
  }

  Future<void> _syncNativeQuickPush() {
    if (_settings == null) return Future.value();
    return _nativeBridge.syncQuickPushConfig(
      deviceId: settings.deviceId,
      deviceName: settings.deviceName,
      devices: _devices,
      hub: settings.hasHub ? settings.hubConfig : null,
    );
  }

  Future<void> removeDevice(String id) async {
    _devices = _devices.where((d) => d.id != id).toList();
    await _storage.saveDevices(_devices);
    unawaited(_syncNativeQuickPush());
    _syncReverseWsPeers();
    notifyListeners();
  }

  Future<void> updateDevicePermissions(
    String id,
    DevicePermissions permissions,
  ) async {
    _devices = _devices
        .map((d) => d.id == id ? d.copyWith(permissions: permissions) : d)
        .toList();
    await _storage.saveDevices(_devices);
    unawaited(_syncNativeQuickPush());
    _syncReverseWsPeers();
    notifyListeners();
  }

  Future<void> toggleFavorite(String id) async {
    _devices = _sortDevices(
      _devices
          .map((d) => d.id == id ? d.copyWith(isFavorite: !d.isFavorite) : d)
          .toList(),
    );
    await _storage.saveDevices(_devices);
    notifyListeners();
  }

  Future<List<TailscalePeerCandidate>> discoverTailscalePeers() {
    return TailscaleDiscovery.discoverDesktopPeers();
  }

  @override
  Future<void> updateSettings(
    AppSettings next, {
    bool shouldRestartServer = false,
  }) async {
    _settings = next;
    await _storage.saveSettings(next);
    unawaited(_syncNativeQuickPush());
    if (next.autoMonitorClipboard) {
      if (_useDesktopRichClipboard) {
        unawaited(_startDesktopClipboardMonitor());
      } else {
        _clipboardSync?.start();
      }
    } else {
      _stopDesktopClipboardMonitor();
      _clipboardSync?.stop();
    }
    if (Platform.isAndroid) {
      unawaited(_syncNativeImagePolicy());
      unawaited(_nativeBridge.syncImageMuteNative(next.imageMuteUntilMs));
      if (next.keepAliveInBackground) {
        unawaited(
          _nativeBridge.startKeepAlive(
            subtitle: '监听 $preferredLocalIp:${boundPort ?? next.port}',
          ),
        );
      } else {
        unawaited(_nativeBridge.stopKeepAlive());
      }
    }
    if (shouldRestartServer) {
      await restartServer();
    } else {
      notifyListeners();
    }
  }

  Future<SafDirectorySelection?> pickAndroidSafDirectory() async {
    final selected = await _nativeBridge.pickSafDirectory();
    if (selected != null) {
      await updateSettings(
        settings.copyWith(
          safTreeUri: selected.treeUri,
          safDisplayName: selected.displayName,
        ),
      );
    }
    return selected;
  }
}
