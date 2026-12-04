import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// TikTok Repost Tahmin Oyunu - Yerel Sunucu & Chrome/Edge CDP Köprüsü
///
/// Bu sunucu:
/// 1. `public/` klasöründeki web arayüzünü `http://localhost:3000` adresinde sunar.
/// 2. Kullanıcının bilgisayarındaki Chrome veya Edge tarayıcısını özel bir profille
///    (`--remote-debugging-port=9222`) başlatır ve Chrome DevTools Protocol (CDP)
///    üzerinden TikTok oturumuna bağlanır.
/// 3. Kullanıcının takip ettiği / arkadaş olduğu kişileri ve seçilen arkadaşların
///    repostlarını (`/api/repost/item_list/`) yakalar.
/// 4. Yakalanan videoların tarayıcıda 403 hatası almadan oynatılabilmesi için
///    oturum çerezleriyle `/api/video-proxy` üzerinden video akışı sağlar.

const int kServerPort = 3000;
const int kCdpPort = 9222;

void main() async {
  final app = RepostGameServer();
  await app.init();
  await app.start();
}

class RepostGameServer {
  final Directory workspaceDir = Directory.current;
  late final Directory dataDir;
  late final Directory publicDir;
  late final Directory sessionDir;
  late final File stateFile;

  /// Kalıcı uygulama durumu
  Map<String, dynamic> state = {
    'currentUser': null, // { uniqueId, nickname, avatar, secUid }
    'friends': <String, dynamic>{}, // uniqueId -> Friend map
    'reposts': <String, dynamic>{}, // uniqueId -> List<Repost map>
    'cookiesHeader': '',
    'userAgent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
  };

  /// Canlı tarama (scraping) durumu
  Map<String, dynamic> scrapeStatus = {
    'isScraping': false,
    'mode': '', // 'following' | 'reposts'
    'currentFriend': '',
    'completedCount': 0,
    'totalCount': 0,
    'logs': <String>[],
  };

  final CDPController cdp = CDPController(port: kCdpPort);

  Future<void> init() async {
    dataDir = Directory('${workspaceDir.path}${Platform.pathSeparator}data');
    publicDir = Directory('${workspaceDir.path}${Platform.pathSeparator}public');
    sessionDir =
        Directory('${workspaceDir.path}${Platform.pathSeparator}.tiktok_session');

    if (!dataDir.existsSync()) dataDir.createSync(recursive: true);
    if (!publicDir.existsSync()) publicDir.createSync(recursive: true);
    if (!sessionDir.existsSync()) sessionDir.createSync(recursive: true);

    stateFile = File('${dataDir.path}${Platform.pathSeparator}state.json');
    if (stateFile.existsSync()) {
      try {
        final content = await stateFile.readAsString();
        final decoded = jsonDecode(content) as Map<String, dynamic>;
        state['currentUser'] = decoded['currentUser'];
        state['friends'] =
            (decoded['friends'] as Map<String, dynamic>?) ?? <String, dynamic>{};
        state['reposts'] =
            (decoded['reposts'] as Map<String, dynamic>?) ?? <String, dynamic>{};
        state['cookiesHeader'] = decoded['cookiesHeader'] ?? '';
        state['userAgent'] = decoded['userAgent'] ?? state['userAgent'];
        print(
            '[Durum] Kayıtlı veri yüklendi: ${(state['friends'] as Map).length} arkadaş, '
            '${_countTotalReposts()} toplam repost.');
      } catch (e) {
        print('[Uyarı] state.json okunamadı, yeni durum oluşturuluyor: $e');
      }
    }

    // Eski geçici package.json varsa temizle
    final pkgFile =
        File('${workspaceDir.path}${Platform.pathSeparator}package.json');
    if (pkgFile.existsSync()) {
      try {
        pkgFile.deleteSync();
      } catch (_) {}
    }

    cdp.onNetworkJson = _handleInterceptedJson;
  }

  Future<void> saveState() async {
    try {
      final encoded = const JsonEncoder.withIndent('  ').convert(state);
      await stateFile.writeAsString(encoded);
    } catch (e) {
      print('[Hata] Durum kaydedilemedi: $e');
    }
  }

  int _countTotalReposts() {
    final repostsMap = state['reposts'] as Map<String, dynamic>;
    int total = 0;
    for (final list in repostsMap.values) {
      if (list is List) total += list.length;
    }
    return total;
  }

  void _addLog(String message) {
    final time = DateTime.now().toIso8601String().substring(11, 19);
    final line = '[$time] $message';
    print(line);
    final logs = scrapeStatus['logs'] as List<String>;
    logs.add(line);
    if (logs.length > 80) {
      logs.removeAt(0);
    }
  }

  // Aktif yakalama tamponları
  final List<Map<String, dynamic>> _interceptedUsersBuffer = [];
  final Set<String> _suggestedBlacklist = {};
  final List<Map<String, dynamic>> _interceptedRepostsBuffer = [];
  String? _activeScrapingFriend;
  String? _activeScrapingSecUid;
  bool _isCapturingFollowingModal = false;

  void _handleInterceptedJson(String url, Map<String, dynamic> data) {
    // 1. SADECE Takip Edilenler (Following) modalı açıkken ve önerilenler (scene=18) değilken yakala
    if (_isCapturingFollowingModal &&
        (url.contains('/api/user/list') ||
            url.contains('/api/relation/following/list'))) {
      // scene=18 TikTok'un "Tanıyor olabileceğiniz kişiler / Önerilenler" listesidir, kesinlikle yoksay!
      if (url.contains('scene=18') || url.contains('scene=10')) {
        return;
      }
      final userList = data['userList'];
      if (userList is List) {
        int added = 0;
        for (final item in userList) {
          if (item is Map<String, dynamic>) {
            final user = (item['user'] as Map<String, dynamic>?) ?? item;
            final uniqueId = (user['uniqueId'] ?? '').toString().trim();
            // Sadece rakamlardan oluşan dahili ID'leri veya kara listedeki önerileri reddet
            if (uniqueId.isEmpty ||
                RegExp(r'^\d+$').hasMatch(uniqueId) ||
                _suggestedBlacklist.contains(uniqueId.toLowerCase())) {
              continue;
            }
            // relation: 0 = takip edilmiyor (öneri), 1 = takip ediliyor, 2 = karşılıklı arkadaş
            final rel = user['relation'] ?? item['relation'];
            if (rel == 0) {
              _suggestedBlacklist.add(uniqueId.toLowerCase());
              continue;
            }

            if (!_interceptedUsersBuffer
                .any((u) => u['uniqueId'] == uniqueId)) {
              _interceptedUsersBuffer.add({
                'uniqueId': uniqueId,
                'nickname':
                    (user['nickname'] ?? user['nickName'] ?? uniqueId).toString(),
                'avatar': (user['avatarMedium'] ??
                        user['avatarThumb'] ??
                        user['avatarLarger'] ??
                        '')
                    .toString(),
                'secUid': (user['secUid'] ?? '').toString(),
                'privateAccount': user['privateAccount'] == true,
              });
              added++;
            }
          }
        }
        if (added > 0) {
          _addLog('Takip edilenlerden $added kişi yakalandı.');
        }
      }
    }

    // 2. Repost listesi API yanıtı (/api/repost/item_list/)
    if (_activeScrapingFriend != null &&
        url.contains('/api/repost/item_list')) {
      if (_activeScrapingSecUid != null &&
          _activeScrapingSecUid!.isNotEmpty &&
          url.contains('secUid=') &&
          !url.contains(Uri.encodeComponent(_activeScrapingSecUid!)) &&
          !url.contains(_activeScrapingSecUid!)) {
        return;
      }
      final itemList = data['itemList'];
      if (itemList is List) {
        int count = 0;
        for (final raw in itemList) {
          if (raw is Map<String, dynamic>) {
            final parsed = _parseTikTokItem(raw);
            if (parsed != null) {
              _interceptedRepostsBuffer.add(parsed);
              count++;
            }
          }
        }
        if (count > 0) {
          _addLog(
              '${_activeScrapingFriend != null ? "@$_activeScrapingFriend için " : ""}$count repost verisi yakalandı.');
        }
      }
    }
  }

  Map<String, dynamic>? _parseTikTokItem(Map<String, dynamic> raw) {
    final id = (raw['id'] ?? '').toString();
    if (id.isEmpty) return null;

    final desc = (raw['desc'] ?? '').toString();
    final createTime = raw['createTime'] ?? 0;

    final author = (raw['author'] as Map<String, dynamic>?) ?? {};
    final authorUniqueId = (author['uniqueId'] ?? '').toString();
    final authorNickname = (author['nickname'] ?? authorUniqueId).toString();
    final authorAvatar =
        (author['avatarThumb'] ?? author['avatarMedium'] ?? '').toString();

    final video = (raw['video'] as Map<String, dynamic>?) ?? {};
    String playAddr = '';
    if (video['playAddr'] is String) {
      playAddr = video['playAddr'] as String;
    } else if (video['playAddr'] is Map) {
      final urlList = (video['playAddr'] as Map)['urlList'] ??
          (video['playAddr'] as Map)['UrlList'];
      if (urlList is List && urlList.isNotEmpty) {
        playAddr = urlList.first.toString();
      }
    }
    if (playAddr.isEmpty && video['PlayAddrStruct'] is Map) {
      final urlList = (video['PlayAddrStruct'] as Map)['UrlList'] ??
          (video['PlayAddrStruct'] as Map)['urlList'];
      if (urlList is List && urlList.isNotEmpty) {
        playAddr = urlList.first.toString();
      }
    }
    if (playAddr.isEmpty && video['bitrateInfo'] is List) {
      final bitrates = video['bitrateInfo'] as List;
      if (bitrates.isNotEmpty && bitrates.first is Map) {
        final pa = (bitrates.first as Map)['PlayAddr'] ??
            (bitrates.first as Map)['playAddr'];
        if (pa is Map) {
          final urlList = pa['UrlList'] ?? pa['urlList'];
          if (urlList is List && urlList.isNotEmpty) {
            playAddr = urlList.first.toString();
          }
        }
      }
    }

    String downloadAddr = '';
    if (video['downloadAddr'] is String) {
      downloadAddr = video['downloadAddr'] as String;
    } else if (video['downloadAddr'] is Map) {
      final urlList = (video['downloadAddr'] as Map)['urlList'] ??
          (video['downloadAddr'] as Map)['UrlList'];
      if (urlList is List && urlList.isNotEmpty) {
        downloadAddr = urlList.first.toString();
      }
    }

    String cover = '';
    if (video['cover'] is String) {
      cover = video['cover'] as String;
    } else if (video['dynamicCover'] is String) {
      cover = video['dynamicCover'] as String;
    }

    // Fotoğraf galerisi (imagePost) kontrolü
    final List<String> images = [];
    if (raw['imagePost'] is Map) {
      final imgList = (raw['imagePost'] as Map)['images'];
      if (imgList is List) {
        for (final img in imgList) {
          if (img is Map && img['imageURL'] is Map) {
            final urls = (img['imageURL'] as Map)['urlList'];
            if (urls is List && urls.isNotEmpty) {
              images.add(urls.first.toString());
            }
          }
        }
      }
    }

    final music = (raw['music'] as Map<String, dynamic>?) ?? {};
    final musicTitle = (music['title'] ?? '').toString();
    final musicAuthor = (music['authorName'] ?? '').toString();
    final musicUrl = (music['playUrl'] ?? '').toString();

    final stats = (raw['stats'] as Map<String, dynamic>?) ?? {};

    return {
      'id': id,
      'desc': desc,
      'createTime': createTime,
      'author': {
        'uniqueId': authorUniqueId,
        'nickname': authorNickname,
        'avatar': authorAvatar,
      },
      'video': {
        'playAddr': playAddr,
        'downloadAddr': downloadAddr,
        'cover': cover,
        'duration': video['duration'] ?? 0,
      },
      'images': images,
      'isPhotoPost': images.isNotEmpty,
      'music': {
        'title': musicTitle,
        'author': musicAuthor,
        'playUrl': musicUrl,
      },
      'stats': {
        'diggCount': stats['diggCount'] ?? 0,
        'commentCount': stats['commentCount'] ?? 0,
        'shareCount': stats['shareCount'] ?? 0,
        'playCount': stats['playCount'] ?? 0,
      },
      'permalink': authorUniqueId.isNotEmpty
          ? 'https://www.tiktok.com/@$authorUniqueId/video/$id'
          : 'https://www.tiktok.com/embed/v2/$id',
    };
  }

  Future<void> start() async {
    final envPort = int.tryParse(Platform.environment['PORT'] ?? '');
    final port = envPort ?? kServerPort;
    final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    server.autoCompress = true;
    print('=============================================================');
    print('  TikTok Repost Tahmin Oyunu Sunucusu Başlatıldı!');
    print('  Tarayıcınızda açın: http://localhost:$port');
    print('=============================================================');

    await for (final HttpRequest req in server) {
      _handleRequest(req);
    }
  }

  /// Siteler arası istek (CSRF) koruması: Origin başlığı varsa Host ile eşleşmelidir.
  bool _isAllowedOriginRequest(HttpRequest req) {
    final origin = req.headers.value('origin');
    if (origin == null || origin.isEmpty || origin == 'null') return true;
    try {
      final originUri = Uri.parse(origin);
      final hostHeader = (req.headers.value('x-forwarded-host') ??
              req.headers.value('host') ??
              '')
          .split(',')
          .first
          .trim()
          .toLowerCase();
      if (hostHeader.isEmpty) return true;
      final hostOnly = hostHeader.split(':').first;
      return originUri.host.toLowerCase() == hostOnly;
    } catch (_) {
      return false;
    }
  }

  /// Oturum çerezlerinin yalnızca TikTok sunucularına gönderilmesini garanti eder.
  bool _isAllowedTikTokMediaUrl(Uri uri) {
    if (uri.scheme != 'https') return false;
    final h = uri.host.toLowerCase();
    const allowedSuffixes = [
      '.tiktok.com',
      '.tiktokcdn.com',
      '.tiktokcdn-us.com',
      '.tiktokv.com',
    ];
    return allowedSuffixes.any((s) => h.endsWith(s));
  }

  Future<void> _handleRequest(HttpRequest req) async {
    if (!_isAllowedOriginRequest(req)) {
      req.response.statusCode = HttpStatus.forbidden;
      req.response.write('Forbidden');
      await req.response.close();
      return;
    }

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    req.response.headers.set('X-Content-Type-Options', 'nosniff');
    req.response.headers.set('Referrer-Policy', 'no-referrer');

    final path = req.uri.path;
    try {
      if (path.startsWith('/api/')) {
        await _handleApi(req);
      } else {
        await _serveStatic(req);
      }
    } catch (e, st) {
      print('[Sunucu Hatası] $path: $e\n$st');
      try {
        _sendJson(req, {'ok': false, 'error': e.toString()}, status: 500);
      } catch (_) {}
    }
  }

  Future<void> _handleApi(HttpRequest req) async {
    final path = req.uri.path;

    if (path == '/api/status' && req.method == 'GET') {
      final browserConnected = await cdp.isBrowserRunning();
      _sendJson(req, {
        'ok': true,
        'browserConnected': browserConnected,
        'currentUser': state['currentUser'],
        'friends': _buildFriendsListResponse(),
        'totalReposts': _countTotalReposts(),
        'scrapeStatus': scrapeStatus,
      });
      return;
    }

    if (path == '/api/auth/open' && req.method == 'POST') {
      _addLog('TikTok giriş penceresi açılıyor...');
      await cdp.ensureBrowserAndConnect(
        sessionDir: sessionDir.path,
        initialUrl: 'https://www.tiktok.com/login',
        bringToFront: true,
      );
      // Arka planda oturum kontrolü başlat
      _pollForLogin();
      _sendJson(req, {
        'ok': true,
        'message':
            'TikTok penceresi açıldı (Görev çubuğundaki Chrome penceresini kontrol edin).',
      });
      return;
    }

    if (path == '/api/auth/check' && req.method == 'POST') {
      final user = await _checkAndExtractLoggedInUser(navigateIfNeeded: true);
      _sendJson(req, {
        'ok': true,
        'isLoggedIn': user != null,
        'currentUser': user,
      });
      return;
    }

    if (path == '/api/auth/logout' && req.method == 'POST') {
      state['currentUser'] = null;
      state['cookiesHeader'] = '';
      state['friends'] = <String, dynamic>{};
      state['reposts'] = <String, dynamic>{};
      (scrapeStatus['logs'] as List).clear();
      await saveState();
      await cdp.closeBrowser();
      // Chrome profil çerezlerini de temizle ki sonraki açılışta eski hesaba otomatik girmesin
      await Future.delayed(const Duration(milliseconds: 500));
      try {
        if (sessionDir.existsSync()) {
          sessionDir.deleteSync(recursive: true);
        }
      } catch (_) {}
      try {
        if (!sessionDir.existsSync()) {
          sessionDir.createSync(recursive: true);
        }
      } catch (_) {}
      _sendJson(req, {'ok': true});
      return;
    }

    if (path == '/api/browser/view' && req.method == 'GET') {
      await cdp.ensureBrowserAndConnect(
        sessionDir: sessionDir.path,
        initialUrl: 'https://www.tiktok.com/login',
      );
      final metaJson = await cdp.evaluateJs('''
        JSON.stringify({
          url: window.location.href || '',
          width: window.innerWidth || 1150,
          height: window.innerHeight || 820
        })
      ''');
      Map<String, dynamic> meta = {
        'url': '',
        'width': 1150,
        'height': 820,
      };
      if (metaJson.isNotEmpty) {
        try {
          meta = jsonDecode(metaJson) as Map<String, dynamic>;
        } catch (_) {}
      }

      final shotRes = await cdp.sendCommand('Page.captureScreenshot', {
        'format': 'jpeg',
        'quality': 75,
      });
      final shotData =
          ((shotRes['result'] as Map<String, dynamic>?)?['data'] ?? '')
              .toString();

      // URL /login dışına çıktıysa giriş yapılmış mı kontrol et
      final currentUrl = (meta['url'] ?? '').toString();
      if (currentUrl.contains('tiktok.com') &&
          !currentUrl.contains('/login') &&
          state['currentUser'] == null) {
        await _checkAndExtractLoggedInUser(navigateIfNeeded: false);
      }

      _sendJson(req, {
        'ok': true,
        'screenshot': shotData,
        'url': currentUrl,
        'width': meta['width'] ?? 1150,
        'height': meta['height'] ?? 820,
        'currentUser': state['currentUser'],
      });
      return;
    }

    if (path == '/api/browser/input' && req.method == 'POST') {
      await cdp.ensureConnected(sessionDir: sessionDir.path);
      final body = await _readJsonBody(req);
      final action = (body['action'] ?? '').toString();
      final x = (body['x'] is num) ? (body['x'] as num).toDouble() : 0.0;
      final y = (body['y'] is num) ? (body['y'] as num).toDouble() : 0.0;

      if (action == 'click') {
        await cdp.dispatchClick(x, y);
      } else if (action == 'mousedown') {
        await cdp.sendCommand('Input.dispatchMouseEvent', {
          'type': 'mouseMoved',
          'x': x,
          'y': y,
        });
        await cdp.sendCommand('Input.dispatchMouseEvent', {
          'type': 'mousePressed',
          'x': x,
          'y': y,
          'button': 'left',
          'buttons': 1,
          'clickCount': 1,
        });
      } else if (action == 'mousemove') {
        await cdp.sendCommand('Input.dispatchMouseEvent', {
          'type': 'mouseMoved',
          'x': x,
          'y': y,
          'button': 'left',
          'buttons': 1,
        });
      } else if (action == 'mouseup') {
        await cdp.sendCommand('Input.dispatchMouseEvent', {
          'type': 'mouseReleased',
          'x': x,
          'y': y,
          'button': 'left',
          'buttons': 0,
          'clickCount': 1,
        });
      } else if (action == 'wheel') {
        final deltaX =
            (body['deltaX'] is num) ? (body['deltaX'] as num).toDouble() : 0.0;
        final deltaY =
            (body['deltaY'] is num) ? (body['deltaY'] as num).toDouble() : 0.0;
        await cdp.sendCommand('Input.dispatchMouseEvent', {
          'type': 'mouseWheel',
          'x': x,
          'y': y,
          'deltaX': deltaX,
          'deltaY': deltaY,
        });
      } else if (action == 'text') {
        final text = (body['text'] ?? '').toString();
        if (text.isNotEmpty) {
          await cdp.sendCommand('Input.insertText', {'text': text});
        }
      } else if (action == 'key') {
        final key = (body['key'] ?? '').toString();
        await cdp.dispatchKey(key);
      } else if (action == 'navigate') {
        final url = (body['url'] ?? '').toString();
        if (url.isNotEmpty) {
          await cdp.navigate(url);
        }
      }

      _sendJson(req, {'ok': true});
      return;
    }

    if (path == '/api/friends/fetch-following' && req.method == 'POST') {
      if (scrapeStatus['isScraping'] == true) {
        _sendJson(req, {
          'ok': false,
          'error': 'Şu anda başka bir tarama işlemi devam ediyor.'
        });
        return;
      }
      // Asenkron olarak başlat, durumu /api/status üzerinden takip edilebilir
      unawaited(_scrapeFollowingAndFriends());
      _sendJson(req, {
        'ok': true,
        'message': 'Takip edilenler ve arkadaşlar taranıyor...',
      });
      return;
    }

    if (path == '/api/friends/add' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final rawInput = (body['username'] ?? '').toString();
      final parts = rawInput
          .split(RegExp(r'[\s,;]+'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();

      final friendsMap = state['friends'] as Map<String, dynamic>;
      final List<String> added = [];

      for (var part in parts) {
        // URL ise @username kısmını ayıkla
        final match = RegExp(r'tiktok\.com/@([a-zA-Z0-9._]+)').firstMatch(part);
        String clean = match != null ? match.group(1)! : part;
        if (clean.startsWith('@')) clean = clean.substring(1);
        clean = clean.replaceAll(RegExp(r'[^a-zA-Z0-9._]'), '');
        if (clean.isEmpty) continue;

        final existing = friendsMap[clean] as Map<String, dynamic>?;
        friendsMap[clean] = {
          'uniqueId': clean,
          'nickname': existing?['nickname'] ?? clean,
          'avatar': existing?['avatar'] ?? '',
          'secUid': existing?['secUid'] ?? '',
          'selected': true,
          'source': existing?['source'] ?? 'manual',
          'lastScrapedAt': existing?['lastScrapedAt'],
        };
        added.add(clean);
      }

      await saveState();
      _sendJson(req, {
        'ok': true,
        'added': added,
        'friends': _buildFriendsListResponse(),
      });
      return;
    }

    if (path == '/api/friends/toggle' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final friendsMap = state['friends'] as Map<String, dynamic>;

      if (body['all'] != null) {
        final selectAll = body['all'] == true;
        for (final entry in friendsMap.values) {
          if (entry is Map<String, dynamic>) {
            entry['selected'] = selectAll;
          }
        }
      } else {
        final uniqueId = (body['uniqueId'] ?? '').toString();
        if (friendsMap.containsKey(uniqueId)) {
          final friend = friendsMap[uniqueId] as Map<String, dynamic>;
          friend['selected'] =
              body['selected'] ?? !(friend['selected'] == true);
        }
      }

      await saveState();
      _sendJson(req, {
        'ok': true,
        'friends': _buildFriendsListResponse(),
      });
      return;
    }

    if (path == '/api/friends/remove' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final uniqueId = (body['uniqueId'] ?? '').toString();
      final friendsMap = state['friends'] as Map<String, dynamic>;
      final repostsMap = state['reposts'] as Map<String, dynamic>;

      friendsMap.remove(uniqueId);
      repostsMap.remove(uniqueId);

      await saveState();
      _sendJson(req, {
        'ok': true,
        'friends': _buildFriendsListResponse(),
      });
      return;
    }

    if (path == '/api/friends/clear' && req.method == 'POST') {
      state['friends'] = <String, dynamic>{};
      state['reposts'] = <String, dynamic>{};
      await saveState();
      _sendJson(req, {
        'ok': true,
        'friends': <Map<String, dynamic>>[],
      });
      return;
    }

    if (path == '/api/reposts/scrape' && req.method == 'POST') {
      if (scrapeStatus['isScraping'] == true) {
        _sendJson(req, {
          'ok': false,
          'error': 'Şu anda devam eden bir tarama işlemi var.'
        });
        return;
      }

      final body = await _readJsonBody(req);
      final onlyUnscraped = body['onlyUnscraped'] == true;
      final singleUser = body['uniqueId']?.toString();
      final maxScrolls = (body['maxScrolls'] is int)
          ? (body['maxScrolls'] as int).clamp(1, 10)
          : 3;

      final friendsMap = state['friends'] as Map<String, dynamic>;
      final repostsMap = state['reposts'] as Map<String, dynamic>;
      List<String> targets = [];

      if (singleUser != null && singleUser.isNotEmpty) {
        targets = [singleUser];
      } else {
        for (final entry in friendsMap.entries) {
          final f = entry.value as Map<String, dynamic>;
          if (f['selected'] == true) {
            final existing = repostsMap[entry.key];
            if (onlyUnscraped && existing is List && existing.isNotEmpty) {
              continue;
            }
            targets.add(entry.key);
          }
        }
      }

      if (targets.isEmpty) {
        _sendJson(req, {
          'ok': false,
          'error':
              'Taranacak seçili arkadaş bulunamadı. Lütfen en az 2 arkadaş seçin.'
        });
        return;
      }

      unawaited(_scrapeRepostsForFriends(targets, maxScrolls: maxScrolls));
      _sendJson(req, {
        'ok': true,
        'targets': targets,
        'message': '${targets.length} arkadaşın repostları çekiliyor...',
      });
      return;
    }

    if (path == '/api/reposts/stop' && req.method == 'POST') {
      scrapeStatus['isScraping'] = false;
      _addLog('Tarama kullanıcı tarafından durduruldu.');
      _sendJson(req, {'ok': true});
      return;
    }

    if (path == '/api/game/pool' && req.method == 'GET') {
      final pool = _buildGamePool();
      _sendJson(req, {
        'ok': true,
        'friends': pool['friends'],
        'items': pool['items'],
      });
      return;
    }

    if (path == '/api/video-proxy' && req.method == 'GET') {
      await _handleVideoProxy(req);
      return;
    }

    if (path == '/api/media-proxy' && req.method == 'GET') {
      await _handleMediaProxy(req);
      return;
    }

    _sendJson(req, {'ok': false, 'error': 'Endpoint bulunamadı: $path'},
        status: 404);
  }

  List<Map<String, dynamic>> _buildFriendsListResponse() {
    final friendsMap = state['friends'] as Map<String, dynamic>;
    final repostsMap = state['reposts'] as Map<String, dynamic>;
    final List<Map<String, dynamic>> result = [];

    for (final entry in friendsMap.entries) {
      final f = Map<String, dynamic>.from(entry.value as Map);
      final userReposts = repostsMap[entry.key];
      f['repostCount'] = (userReposts is List) ? userReposts.length : 0;
      result.add(f);
    }

    // Seçili olanlar ve repost sayısı yüksek olanlar üstte
    result.sort((a, b) {
      final aSel = a['selected'] == true ? 1 : 0;
      final bSel = b['selected'] == true ? 1 : 0;
      if (aSel != bSel) return bSel.compareTo(aSel);
      final aCnt = (a['repostCount'] as int?) ?? 0;
      final bCnt = (b['repostCount'] as int?) ?? 0;
      if (aCnt != bCnt) return bCnt.compareTo(aCnt);
      return (a['uniqueId'] ?? '')
          .toString()
          .compareTo((b['uniqueId'] ?? '').toString());
    });

    return result;
  }

  Map<String, dynamic> _buildGamePool() {
    final friendsMap = state['friends'] as Map<String, dynamic>;
    final repostsMap = state['reposts'] as Map<String, dynamic>;

    final List<Map<String, dynamic>> activeFriends = [];
    // videoId -> Map (aynı videoyu birden fazla arkadaş repostlamış olabilir!)
    final Map<String, Map<String, dynamic>> mergedItems = {};

    for (final entry in friendsMap.entries) {
      final uniqueId = entry.key;
      final friend = entry.value as Map<String, dynamic>;
      if (friend['selected'] != true) continue;

      final list = repostsMap[uniqueId];
      final count = (list is List) ? list.length : 0;

      activeFriends.add({
        'uniqueId': uniqueId,
        'nickname': friend['nickname'] ?? uniqueId,
        'avatar': friend['avatar'] ?? '',
        'repostCount': count,
      });

      if (list is List) {
        for (final rawItem in list) {
          if (rawItem is Map) {
            final item = Map<String, dynamic>.from(rawItem);
            final videoId = (item['id'] ?? '').toString();
            if (videoId.isEmpty) continue;

            if (mergedItems.containsKey(videoId)) {
              final existing = mergedItems[videoId]!;
              final repostedBy =
                  (existing['repostedBy'] as List).cast<String>();
              if (!repostedBy.contains(uniqueId)) {
                repostedBy.add(uniqueId);
              }
            } else {
              item['repostedBy'] = <String>[uniqueId];
              item['primaryFriend'] = uniqueId;
              mergedItems[videoId] = item;
            }
          }
        }
      }
    }

    return {
      'friends': activeFriends,
      'items': mergedItems.values.toList(),
    };
  }

  /// Arka planda kullanıcı giriş yapana kadar kontrol eder
  Future<void> _pollForLogin() async {
    for (int i = 0; i < 60; i++) {
      await Future.delayed(const Duration(seconds: 2));
      if (!await cdp.isBrowserRunning()) break;
      final user = await _checkAndExtractLoggedInUser(navigateIfNeeded: false);
      if (user != null) {
        _addLog('TikTok girişi algılandı: @${user['uniqueId']}');
        break;
      }
    }
  }

  Future<Map<String, dynamic>?> _checkAndExtractLoggedInUser({
    bool navigateIfNeeded = false,
  }) async {
    try {
      await cdp.ensureConnected(sessionDir: sessionDir.path);
      await _syncCookiesAndUA();

      final cookies = state['cookiesHeader'].toString();
      final hasSessionCookie = cookies.contains('sessionid=') ||
          cookies.contains('sid_tt=') ||
          cookies.contains('uid_tt=');

      // Sayfadan kullanıcı bilgisini çekmeyi dene
      final evalRes = await cdp.evaluateJs('''
        (() => {
          try {
            const el = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
            if (el) {
              const data = JSON.parse(el.textContent);
              const u = data?.__DEFAULT_SCOPE__?.['webapp.app-context']?.user;
              if (u && (u.uniqueId || u.uid)) {
                return JSON.stringify({
                  uniqueId: u.uniqueId || '',
                  nickname: u.nickName || u.nickname || u.uniqueId || '',
                  avatar: Array.isArray(u.avatarUri) ? (u.avatarUri[0] || '') : (u.avatarUri || u.avatarThumb || ''),
                  secUid: u.secUid || '',
                  uid: u.uid || ''
                });
              }
            }
            // DOM üzerinden profil linkini kontrol et
            const navProfile = document.querySelector('[data-e2e="nav-profile"]');
            if (navProfile) {
              const href = navProfile.getAttribute('href') || '';
              const m = href.match(/\\/@([a-zA-Z0-9._]+)/);
              if (m && m[1]) {
                const img = navProfile.querySelector('img');
                return JSON.stringify({
                  uniqueId: m[1],
                  nickname: m[1],
                  avatar: img ? img.src : '',
                  secUid: '',
                  uid: ''
                });
              }
            }
          } catch (e) {}
          return '';
        })()
      ''');

      if (evalRes.isNotEmpty) {
        final userMap = jsonDecode(evalRes) as Map<String, dynamic>;
        if ((userMap['uniqueId'] ?? '').toString().isNotEmpty) {
          state['currentUser'] = userMap;
          await saveState();
          return userMap;
        }
      }

      if (hasSessionCookie && navigateIfNeeded) {
        await cdp.navigate('https://www.tiktok.com/');
        await Future.delayed(const Duration(seconds: 3));
        return await _checkAndExtractLoggedInUser(navigateIfNeeded: false);
      }
    } catch (e) {
      print('[Auth Kontrol Hatası] $e');
    }
    return null;
  }

  Future<void> _syncCookiesAndUA() async {
    try {
      final cookies = await cdp.getCookies([
        'https://www.tiktok.com',
        'https://www.tiktok.com/',
      ]);
      if (cookies.isNotEmpty) {
        final parts = <String>[];
        for (final c in cookies) {
          final name = c['name']?.toString() ?? '';
          final value = c['value']?.toString() ?? '';
          if (name.isNotEmpty) {
            parts.add('$name=$value');
          }
        }
        state['cookiesHeader'] = parts.join('; ');
      }
      final ua = await cdp.evaluateJs('navigator.userAgent');
      if (ua.isNotEmpty) {
        state['userAgent'] = ua;
      }
    } catch (_) {}
  }

  /// Kullanıcının SADECE takip ettiği kişileri otomatik çeker
  /// (Önerilen / Tanıyor olabileceğiniz kişileri kesinlikle filtreler ve kimseye bildirim göndermez)
  Future<void> _scrapeFollowingAndFriends() async {
    scrapeStatus['isScraping'] = true;
    scrapeStatus['mode'] = 'following';
    scrapeStatus['currentFriend'] = '';
    scrapeStatus['completedCount'] = 0;
    scrapeStatus['totalCount'] = 1;
    (scrapeStatus['logs'] as List).clear();
    _isCapturingFollowingModal = false;

    try {
      _addLog('Tarayıcı bağlantısı kontrol ediliyor...');
      await cdp.ensureBrowserAndConnect(
        sessionDir: sessionDir.path,
        initialUrl: 'https://www.tiktok.com/',
      );
      await _syncCookiesAndUA();

      // Doğrudan __UNIVERSAL_DATA_FOR_REHYDRATION__ veya nav-profile üzerinden gerçek @uniqueId'yi bul
      _addLog('Giriş yapan hesap bilgisi doğrulanıyor...');
      final detectedUser =
          await _checkAndExtractLoggedInUser(navigateIfNeeded: true);

      String myUsername = (detectedUser?['uniqueId'] ?? '').toString();
      if (myUsername.isEmpty) {
        final navHref = await cdp.evaluateJs('''
          (() => {
            const btn = document.querySelector('[data-e2e="nav-profile"]');
            return btn ? (btn.getAttribute('href') || '') : '';
          })()
        ''');
        final m = RegExp(r'/@([a-zA-Z0-9._]+)').firstMatch(navHref);
        if (m != null) {
          myUsername = m.group(1)!;
        }
      }

      if (myUsername.isEmpty) {
        _addLog(
            'HATA: TikTok hesabınıza giriş yapılmamış görünüyor. Lütfen önce giriş yapın.');
        return;
      }

      final profileUrl = 'https://www.tiktok.com/@$myUsername';
      _addLog('@$myUsername profil sayfası açılıyor...');
      await cdp.navigate(profileUrl);
      await _waitForProfileReady(myUsername);
      await _injectNoNotificationSafetyShield();

      // Sayfa ilk açıldığında gelen "Önerilenler (scene=18)" isteklerinin tamamen bitmesini bekle
      await Future.delayed(const Duration(milliseconds: 1200));
      await _extractProfileHeaderInfo(isSelf: true, knownUniqueId: myUsername);

      // ŞİMDİ tamponu temizle ve SADECE Takip Edilenler (Following) modalını dinlemeye başla
      _interceptedUsersBuffer.clear();
      _suggestedBlacklist.clear();
      _isCapturingFollowingModal = true;

      _addLog('Sadece takip edilenler penceresi açılıyor...');
      final clickedFollowing = await cdp.evaluateJs('''
        (() => {
          const el = document.querySelector('[data-e2e="following-count"]') ||
                     document.querySelector('[data-e2e="following"]');
          if (!el) return 'false';
          el.click();
          return 'true';
        })()
      ''');

      if (clickedFollowing != 'true') {
        _addLog('Uyarı: Takip edilenler butonu bulunamadı.');
      }

      await Future.delayed(const Duration(seconds: 2));

      // Modal içindeki listeyi kaydır ve SADECE "Takip ediliyor / Arkadaşlar" olanları topla
      await _scrollAndCollectUsersFromModal(tabLabel: 'Takip Edilenler');
      _isCapturingFollowingModal = false;

      // Önceki otomatik çekilmiş (öneri karışmış olabilecek) listeyi temizle, sadece manuel eklenenleri koru
      final friendsMap = state['friends'] as Map<String, dynamic>;
      final keysToRemove = <String>[];
      for (final entry in friendsMap.entries) {
        final f = entry.value as Map<String, dynamic>;
        if (f['source'] != 'manual') {
          keysToRemove.add(entry.key);
        }
      }
      for (final k in keysToRemove) {
        friendsMap.remove(k);
      }

      int newCount = 0;
      for (final u in _interceptedUsersBuffer) {
        final uid = (u['uniqueId'] ?? '').toString().trim();
        if (uid.isEmpty ||
            RegExp(r'^\d+$').hasMatch(uid) ||
            uid.toLowerCase() == myUsername.toLowerCase() ||
            _suggestedBlacklist.contains(uid.toLowerCase())) {
          continue;
        }
        final isPrivate = u['privateAccount'] == true;
        friendsMap[uid] = {
          'uniqueId': uid,
          'nickname': (u['nickname'] ?? uid).toString(),
          'avatar': (u['avatar'] ?? '').toString(),
          'secUid': (u['secUid'] ?? '').toString(),
          'privateAccount': isPrivate,
          'selected': !isPrivate,
          'source': 'following',
          'lastScrapedAt': null,
        };
        newCount++;
      }

      await _syncCookiesAndUA();
      await saveState();
      _addLog(
          '✅ Tamamlandı! Sadece takip ettiğiniz $newCount kişi listeye eklendi (Önerilen hesaplar filtrelendi).');
    } catch (e) {
      _addLog('Takip edilenler çekilirken hata oluştu: $e');
    } finally {
      _isCapturingFollowingModal = false;
      scrapeStatus['isScraping'] = false;
      scrapeStatus['completedCount'] = 1;
    }
  }

  Future<void> _scrollAndCollectUsersFromModal({required String tabLabel}) async {
    int lastTotal = _interceptedUsersBuffer.length;
    int stagnantRounds = 0;

    for (int step = 0; step < 12; step++) {
      if (scrapeStatus['isScraping'] != true) break;

      // DOM içindeki kullanıcı satırlarını kontrol et:
      // Buton metni "Takip et" / "Follow" / "Sen de takip et" olanlar ÖNERİDİR -> Kara listeye al!
      // Sadece "Takip ediliyor" / "Arkadaşlar" / "Following" / "Friends" olanları kabul et!
      final domCheckJson = await cdp.evaluateJs('''
        (() => {
          const popup = document.querySelector('[data-e2e="follow-info-popup"]') ||
                        document.querySelector('[role="dialog"]');
          if (!popup) return '{"followed":[],"suggested":[]}';

          const links = Array.from(popup.querySelectorAll('a[href*="/@"]'));
          const followed = [];
          const suggested = [];
          const seen = new Set();

          for (const a of links) {
            const href = a.getAttribute('href') || '';
            const m = href.match(/\\/@([a-zA-Z0-9._]+)/);
            if (!m || !m[1] || /^\\d+\$/.test(m[1]) || seen.has(m[1])) continue;
            const uid = m[1];
            seen.add(uid);

            const row = a.closest('li') || a.parentElement?.parentElement?.parentElement || a.parentElement;
            const btn = row ? row.querySelector('button, [data-e2e="follow-button"]') : null;
            const btnText = btn ? (btn.textContent || '').trim().toLowerCase() : '';

            if (btnText === 'follow' || btnText === 'takip et' ||
                btnText === 'follow back' || btnText === 'sen de takip et') {
              suggested.push(uid.toLowerCase());
              continue;
            }

            if (btnText === 'following' || btnText === 'takip ediliyor' ||
                btnText === 'friends' || btnText === 'arkadaşlar' ||
                btnText === 'requested' || btnText === 'istek gönderildi') {
              const img = row ? row.querySelector('img') : null;
              const nickEl = row ? (row.querySelector('[data-e2e*="nickname"]') || row.querySelector('span')) : null;
              followed.push({
                uniqueId: uid,
                nickname: nickEl ? (nickEl.textContent || uid).trim() : uid,
                avatar: img ? (img.src || '') : ''
              });
            }
          }

          // Scrollable konteyneri aşağı kaydır
          const allDivs = Array.from(popup.querySelectorAll('div, ul'));
          const scroller = allDivs.find(el => {
            const st = window.getComputedStyle(el);
            return (st.overflowY === 'auto' || st.overflowY === 'scroll') &&
                   el.scrollHeight > el.clientHeight + 10;
          }) || allDivs.find(el => el.scrollHeight > el.clientHeight + 30);
          if (scroller) {
            scroller.scrollTop = scroller.scrollHeight;
          }

          return JSON.stringify({ followed, suggested });
        })()
      ''');

      if (domCheckJson.isNotEmpty) {
        try {
          final parsed = jsonDecode(domCheckJson) as Map<String, dynamic>;
          final suggestedList = parsed['suggested'];
          if (suggestedList is List) {
            for (final s in suggestedList) {
              final sLower = s.toString().toLowerCase();
              _suggestedBlacklist.add(sLower);
              _interceptedUsersBuffer.removeWhere(
                (u) => (u['uniqueId'] ?? '').toString().toLowerCase() == sLower,
              );
            }
          }
          final followedList = parsed['followed'];
          if (followedList is List) {
            for (final item in followedList) {
              if (item is Map<String, dynamic>) {
                final uid = (item['uniqueId'] ?? '').toString();
                if (uid.isNotEmpty &&
                    !_suggestedBlacklist.contains(uid.toLowerCase()) &&
                    !_interceptedUsersBuffer.any((u) => u['uniqueId'] == uid)) {
                  _interceptedUsersBuffer.add(item);
                }
              }
            }
          }
        } catch (_) {}
      }

      await Future.delayed(const Duration(milliseconds: 1100));

      if (_interceptedUsersBuffer.length == lastTotal) {
        stagnantRounds++;
        if (stagnantRounds >= 3) break;
      } else {
        stagnantRounds = 0;
        lastTotal = _interceptedUsersBuffer.length;
        _addLog('$tabLabel taranıyor... ($lastTotal kişi doğrulandı)');
      }
    }
  }

  /// Yanlışlıkla takip etme, beğenme veya bildirim gitmesini %100 engelleyen güvenlik katmanı
  Future<void> _injectNoNotificationSafetyShield() async {
    await cdp.evaluateJs('''
      (() => {
        if (document.getElementById('rp-safety-shield')) return;
        const style = document.createElement('style');
        style.id = 'rp-safety-shield';
        style.textContent = `
          [data-e2e="follow-button"],
          [data-e2e="unfollow-button"],
          [data-e2e="like-icon"],
          [data-e2e="browse-like-icon"],
          [data-e2e="comment-icon"],
          [data-e2e="share-icon"],
          [data-e2e="message-button"] {
            pointer-events: none !important;
          }
        `;
        document.head?.appendChild(style);
      })()
    ''');
  }

  /// Seçilen arkadaşların repostlarını çeker.
  /// Öncelikle secUid varsa profil sayfasını ziyaret bile etmeden (bildirimsiz & çok hızlı)
  /// doğrudan sayfa içi API ile çeker; gerekirse güvenli modda profildeki Repost sekmesinden alır.
  Future<void> _scrapeRepostsForFriends(
    List<String> friendIds, {
    int maxScrolls = 3,
  }) async {
    scrapeStatus['isScraping'] = true;
    scrapeStatus['mode'] = 'reposts';
    scrapeStatus['completedCount'] = 0;
    scrapeStatus['totalCount'] = friendIds.length;
    (scrapeStatus['logs'] as List).clear();

    try {
      _addLog('TikTok oturumuna bağlanılıyor (Bildirimsiz Güvenli Mod)...');
      await cdp.ensureBrowserAndConnect(
        sessionDir: sessionDir.path,
        initialUrl: 'https://www.tiktok.com/',
      );
      await _syncCookiesAndUA();

      final friendsMap = state['friends'] as Map<String, dynamic>;
      final repostsMap = state['reposts'] as Map<String, dynamic>;

      for (int i = 0; i < friendIds.length; i++) {
        if (scrapeStatus['isScraping'] != true) break;

        final username = friendIds[i];
        if (RegExp(r'^\d+$').hasMatch(username)) {
          continue;
        }
        _activeScrapingFriend = username;
        scrapeStatus['currentFriend'] = username;
        scrapeStatus['completedCount'] = i;

        _interceptedRepostsBuffer.clear();
        final friendObj = friendsMap[username] as Map<String, dynamic>?;
        final secUid = (friendObj?['secUid'] ?? '').toString();
        _activeScrapingSecUid = secUid;
        final myUsername =
            ((state['currentUser'] as Map?)?['uniqueId'] ?? '').toString();
        final isSelfProfile =
            myUsername.isNotEmpty &&
            username.toLowerCase() == myUsername.toLowerCase();

        String silentResult = 'error';
        if (secUid.isNotEmpty && !isSelfProfile) {
          _addLog(
              '(${i + 1}/${friendIds.length}) @$username repostları çekiliyor...');
          silentResult =
              await _fetchRepostsSilentlyViaApi(secUid, maxPages: maxScrolls);
        }

        if (silentResult == 'private_blocked' && !isSelfProfile) {
          if (friendObj != null) {
            friendObj['privateAccount'] = true;
            friendObj['selected'] = false;
            friendObj['lastScrapedAt'] = DateTime.now().toIso8601String();
          }
          repostsMap[username] = <Map<String, dynamic>>[];
          _addLog(
              '🔒 @$username hesabı gizli (TikTok Web sürümü gizli hesapların repost sekmesini kapattığı için çekilemiyor).');
          await saveState();
          continue;
        }

        if (silentResult != 'ok' && _interceptedRepostsBuffer.isEmpty) {
          _addLog(
              '(${i + 1}/${friendIds.length}) @$username profil sayfası kontrol ediliyor...');
          await cdp.navigate('https://www.tiktok.com/@$username');
          await _waitForProfileReady(username);
          await _injectNoNotificationSafetyShield();

          // Arkadaşın avatar, nickname ve secUid bilgisini güncelle
          final headerInfo = await _extractProfileHeaderInfo(
            isSelf: isSelfProfile,
            knownUniqueId: username,
          );
          if (friendObj != null && headerInfo != null) {
            if ((headerInfo['nickname'] ?? '').toString().isNotEmpty) {
              friendObj['nickname'] = headerInfo['nickname'];
            }
            if ((headerInfo['avatar'] ?? '').toString().isNotEmpty) {
              friendObj['avatar'] = headerInfo['avatar'];
            }
            if ((headerInfo['secUid'] ?? '').toString().isNotEmpty) {
              friendObj['secUid'] = headerInfo['secUid'];
            }
          }

          // Eğer ilk başta secUid yoktuysa ve şimdi bulunduysa sessiz API ile dene
          final newSecUid = (friendObj?['secUid'] ?? '').toString();
          if (secUid.isEmpty && newSecUid.isNotEmpty && !isSelfProfile) {
            silentResult = await _fetchRepostsSilentlyViaApi(
              newSecUid,
              maxPages: maxScrolls,
            );
            if (silentResult == 'private_blocked') {
              if (friendObj != null) {
                friendObj['privateAccount'] = true;
                friendObj['selected'] = false;
                friendObj['lastScrapedAt'] = DateTime.now().toIso8601String();
              }
              repostsMap[username] = <Map<String, dynamic>>[];
              _addLog(
                  '🔒 @$username hesabı gizli (TikTok Web sürümü gizli hesapların repost sekmesini kapattığı için çekilemiyor).');
              await saveState();
              continue;
            }
          }

          if (_interceptedRepostsBuffer.isEmpty) {
            final isLocked = await _checkIfProfileIsLocked();
            if (isLocked) {
              if (friendObj != null) {
                friendObj['privateAccount'] = true;
                friendObj['selected'] = false;
              }
              _addLog(
                  '🔒 @$username hesabı gizli, atlanıyor.');
              continue;
            }

            final clickedRepostTab = await _clickRepostTab();
            if (!clickedRepostTab) {
              _addLog('⚠️ @$username profilinde Repost sekmesi bulunamadı.');
              continue;
            }

            // API yanıtının gelmesi için bekle
            for (int w = 0; w < 8; w++) {
              await Future.delayed(const Duration(milliseconds: 500));
              if (_interceptedRepostsBuffer.isNotEmpty) break;
            }

            int lastCount = _interceptedRepostsBuffer.length;
            for (int s = 0; s < maxScrolls; s++) {
              if (scrapeStatus['isScraping'] != true) break;
              final isEmptyRepost = await _checkIfRepostTabEmpty();
              if (isEmptyRepost && _interceptedRepostsBuffer.isEmpty) break;

              await cdp.evaluateJs('window.scrollBy(0, 1400)');
              await Future.delayed(const Duration(milliseconds: 1500));

              if (_interceptedRepostsBuffer.length == lastCount && s >= 1) {
                break;
              }
              lastCount = _interceptedRepostsBuffer.length;
            }

            if (_interceptedRepostsBuffer.isEmpty) {
              final domReposts = await _extractRepostsFromDomFallback(username);
              if (domReposts.isNotEmpty) {
                _interceptedRepostsBuffer.addAll(domReposts);
              }
            }
          }
        }

        // Tekrarlanan video ID'lerini tekilleştir
        final Map<String, Map<String, dynamic>> uniqueReposts = {};
        for (final item in _interceptedRepostsBuffer) {
          final id = (item['id'] ?? '').toString();
          if (id.isNotEmpty) {
            uniqueReposts[id] = item;
          }
        }

        final finalList = uniqueReposts.values.toList();
        repostsMap[username] = finalList;

        if (friendObj != null) {
          friendObj['lastScrapedAt'] = DateTime.now().toIso8601String();
        }

        _addLog(
            '✅ @$username tamamlandı: ${finalList.length} repost kaydedildi.');
        await _syncCookiesAndUA();
        await saveState();
      }

      _addLog(
          '🎉 Tüm tarama tamamlandı! Toplam ${_countTotalReposts()} repost oyuna hazır.');
    } catch (e) {
      _addLog('Repost taraması sırasında hata: $e');
    } finally {
      _activeScrapingFriend = null;
      scrapeStatus['isScraping'] = false;
      scrapeStatus['completedCount'] = scrapeStatus['totalCount'];
      scrapeStatus['currentFriend'] = '';
    }
  }

  /// Profil sayfasına bile gitmeden (bildirimsiz) doğrudan TikTok web oturumu içinden
  /// XMLHttpRequest (TikTok webmssdk imzalı) ile /api/repost/item_list/ uç noktasını çağırır.
  /// Dönüş değerleri: 'ok' | 'private_blocked' | 'error'
  Future<String> _fetchRepostsSilentlyViaApi(
    String secUid, {
    int maxPages = 3,
  }) async {
    try {
      String cursor = '0';
      bool anySuccess = false;

      for (int page = 0; page < maxPages; page++) {
        if (scrapeStatus['isScraping'] != true) break;

        final prevCount = _interceptedRepostsBuffer.length;
        final resJson = await cdp.evaluateJs('''
          (async () => {
            try {
              const url = 'https://www.tiktok.com/api/repost/item_list/?aid=1988&app_language=tr-TR&app_name=tiktok_web&browser_language=tr-TR&browser_name=Mozilla&browser_online=true&browser_platform=Win32&channel=tiktok_web&cookie_enabled=true&count=30&cursor=$cursor&data_collection_enabled=true&device_platform=web_pc&focus_state=true&from_page=user&history_len=4&is_fullscreen=false&is_page_visible=true&os=windows&priority_region=TR&referer=&region=TR&screen_height=1080&screen_width=1920&tz_name=Europe%2FIstanbul&user_is_login=true&webcast_language=tr-TR&secUid=' + encodeURIComponent('$secUid');
              const data = await new Promise((resolve, reject) => {
                const xhr = new XMLHttpRequest();
                xhr.open('GET', url, true);
                xhr.withCredentials = true;
                xhr.onload = () => {
                  try {
                    resolve(JSON.parse(xhr.responseText));
                  } catch (e) {
                    reject(e);
                  }
                };
                xhr.onerror = (e) => reject(e);
                xhr.send();
              });
              return JSON.stringify({
                statusCode: data.statusCode ?? data.status_code ?? -1,
                hasMore: data.hasMore === true,
                cursor: String(data.cursor ?? '0'),
                count: Array.isArray(data.itemList) ? data.itemList.length : 0,
                data: data
              });
            } catch (err) {
              return '';
            }
          })()
        ''');

        if (resJson.isEmpty) break;
        final parsed = jsonDecode(resJson) as Map<String, dynamic>;
        final statusCode = parsed['statusCode'];
        final rawData = parsed['data'];

        // 10222 = ErrBizUserSecret (TikTok Web sürümü gizli hesapların repost listesini gizler)
        if (statusCode == 10222) {
          return 'private_blocked';
        }

        if (statusCode == 0 && rawData is Map<String, dynamic>) {
          anySuccess = true;
          if (_interceptedRepostsBuffer.length == prevCount &&
              rawData['itemList'] is List) {
            for (final raw in (rawData['itemList'] as List)) {
              if (raw is Map<String, dynamic>) {
                final item = _parseTikTokItem(raw);
                if (item != null) _interceptedRepostsBuffer.add(item);
              }
            }
          }
          final hasMore = parsed['hasMore'] == true;
          final nextCursor = (parsed['cursor'] ?? '0').toString();
          if (!hasMore || nextCursor == cursor || nextCursor == '0') {
            break;
          }
          cursor = nextCursor;
          await Future.delayed(const Duration(milliseconds: 350));
        } else {
          break;
        }
      }
      return anySuccess ? 'ok' : 'error';
    } catch (_) {
      return 'error';
    }
  }

  /// Yeni profil sayfasının gerçekten yüklendiğini (eski sayfanın DOM'unun kalmadığını) doğrular
  Future<void> _waitForProfileReady(String expectedUsername) async {
    final targetLower = expectedUsername.toLowerCase();
    for (int i = 0; i < 20; i++) {
      await Future.delayed(const Duration(milliseconds: 500));
      final ready = await cdp.evaluateJs('''
        (() => {
          const path = (window.location.pathname || '').toLowerCase();
          if (!path.startsWith('/@$targetLower')) return false;
          if (document.readyState !== 'complete') return false;
          return Boolean(
            document.querySelector('[data-e2e="user-title"]') ||
            document.querySelector('[data-e2e="user-page"]') ||
            document.querySelector('[data-e2e="repost-tab"]')
          );
        })()
      ''');
      if (ready == 'true') {
        await Future.delayed(const Duration(milliseconds: 700));
        return;
      }
    }
  }

  Future<Map<String, dynamic>?> _extractProfileHeaderInfo({
    required bool isSelf,
    String knownUniqueId = '',
  }) async {
    try {
      final raw = await cdp.evaluateJs('''
        (() => {
          // 1. Önce __UNIVERSAL_DATA_FOR_REHYDRATION__ içinden kesin veriyi kontrol et
          try {
            const el = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
            if (el) {
              const data = JSON.parse(el.textContent);
              const u = data?.__DEFAULT_SCOPE__?.['webapp.user-detail']?.userInfo?.user;
              if (u && u.uniqueId) {
                return JSON.stringify({
                  uniqueId: u.uniqueId,
                  nickname: u.nickname || u.uniqueId,
                  avatar: u.avatarLarger || u.avatarMedium || u.avatarThumb || '',
                  secUid: u.secUid || ''
                });
              }
            }
          } catch (_) {}

          const subEl = document.querySelector('[data-e2e="user-subtitle"]');
          const avatarEl = document.querySelector('[data-e2e="user-avatar"] img') ||
                           document.querySelector('img[alt*="avatar"]');
          return JSON.stringify({
            uniqueId: '$knownUniqueId',
            nickname: subEl ? (subEl.textContent || '').trim() : '$knownUniqueId',
            avatar: avatarEl ? (avatarEl.src || '') : '',
            secUid: ''
          });
        })()
      ''');
      if (raw.isNotEmpty) {
        final info = jsonDecode(raw) as Map<String, dynamic>;
        if (knownUniqueId.isNotEmpty) {
          info['uniqueId'] = knownUniqueId;
        }
        if (isSelf && (info['uniqueId'] ?? '').toString().isNotEmpty) {
          state['currentUser'] = info;
        }
        return info;
      }
    } catch (_) {}
    return null;
  }

  Future<bool> _checkIfProfileIsLocked() async {
    final res = await cdp.evaluateJs('''
      (() => {
        const text = (document.body?.innerText || '').toLowerCase();
        const hasPrivateMsg = text.includes('this account is private') ||
                              text.includes('bu hesap gizli');
        const hasTabs = Boolean(document.querySelector('[data-e2e="repost-tab"]'));
        return hasPrivateMsg && !hasTabs;
      })()
    ''');
    return res == 'true';
  }

  Future<bool> _checkIfRepostTabEmpty() async {
    final res = await cdp.evaluateJs('''
      (() => {
        const text = (document.body?.innerText || '').toLowerCase();
        return text.includes('no videos reposted') ||
               text.includes('no reposts') ||
               text.includes('yeniden paylaşılan video yok') ||
               text.includes('henüz yeniden paylaşım yok');
      })()
    ''');
    return res == 'true';
  }

  Future<bool> _clickRepostTab() async {
    // 1. Önce Repost sekmesini bul ve ekranın ortasına kaydır
    final found = await cdp.evaluateJs('''
      (() => {
        let tab = document.querySelector('[data-e2e="repost-tab"]');
        if (!tab) {
          const candidates = Array.from(document.querySelectorAll('[role="tab"], p, span'));
          tab = candidates.find(el => {
            const t = (el.textContent || '').trim().toLowerCase();
            return t === 'reposts' || t === 'repost' ||
                   t === 'yeniden paylaşılanlar' || t === 'yeniden paylaşım';
          });
        }
        if (!tab) return 'false';
        tab.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' });
        return 'true';
      })()
    ''');
    if (found != 'true') return false;

    await Future.delayed(const Duration(milliseconds: 300));

    // 2. Kaydırma tamamlandıktan sonra sekmenin tam koordinatını al ve gerçek CDP tıklaması gönder
    final coordsJson = await cdp.evaluateJs('''
      (() => {
        let tab = document.querySelector('[data-e2e="repost-tab"]');
        if (!tab) {
          const candidates = Array.from(document.querySelectorAll('[role="tab"], p, span'));
          tab = candidates.find(el => {
            const t = (el.textContent || '').trim().toLowerCase();
            return t === 'reposts' || t === 'repost' ||
                   t === 'yeniden paylaşılanlar' || t === 'yeniden paylaşım';
          });
        }
        if (!tab) return '';
        tab.click();
        const r = tab.getBoundingClientRect();
        return JSON.stringify({
          x: r.left + r.width / 2,
          y: r.top + r.height / 2
        });
      })()
    ''');

    if (coordsJson.isEmpty) return false;
    try {
      final coords = jsonDecode(coordsJson) as Map<String, dynamic>;
      final x = (coords['x'] as num).toDouble();
      final y = (coords['y'] as num).toDouble();
      if (x > 0 && y > 0) {
        await cdp.dispatchClick(x, y);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<List<Map<String, dynamic>>> _extractRepostsFromDomFallback(
    String profileOwner,
  ) async {
    try {
      final raw = await cdp.evaluateJs('''
        (() => {
          const container = document.querySelector('[data-e2e="user-repost-item-list"]');
          if (!container) return '[]';
          const links = Array.from(container.querySelectorAll('a[href*="/video/"], a[href*="/photo/"]'));
          const items = [];
          const seen = new Set();
          for (const a of links) {
            const href = a.getAttribute('href') || '';
            const m = href.match(/\\/@([a-zA-Z0-9._]+)\\/(?:video|photo)\\/(\\d+)/);
            if (!m) continue;
            const authorId = m[1];
            const videoId = m[2];
            if (seen.has(videoId)) continue;
            seen.add(videoId);
            const img = a.querySelector('img');
            items.push({
              id: videoId,
              desc: img ? (img.getAttribute('alt') || '') : '',
              authorUniqueId: authorId,
              cover: img ? (img.src || '') : '',
              permalink: href.startsWith('http') ? href : ('https://www.tiktok.com' + href)
            });
          }
          return JSON.stringify(items);
        })()
      ''');

      if (raw.isEmpty) return [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];

      final List<Map<String, dynamic>> results = [];
      for (final item in decoded) {
        if (item is Map<String, dynamic>) {
          results.add({
            'id': item['id'],
            'desc': item['desc'] ?? '',
            'createTime': 0,
            'author': {
              'uniqueId': item['authorUniqueId'] ?? '',
              'nickname': item['authorUniqueId'] ?? '',
              'avatar': '',
            },
            'video': {
              'playAddr': '',
              'downloadAddr': '',
              'cover': item['cover'] ?? '',
              'duration': 0,
            },
            'images': <String>[],
            'isPhotoPost': false,
            'music': {'title': '', 'author': '', 'playUrl': ''},
            'stats': {
              'diggCount': 0,
              'commentCount': 0,
              'shareCount': 0,
              'playCount': 0,
            },
            'permalink': item['permalink'] ?? '',
          });
        }
      }
      return results;
    } catch (_) {
      return [];
    }
  }

  /// TikTok video CDN akışını oturum çerezleri ve Referer başlığı ile tarayıcıya aktarır
  Future<void> _handleVideoProxy(HttpRequest req) async {
    final videoId = req.uri.queryParameters['id'] ?? '';
    final friendId = req.uri.queryParameters['friend'] ?? '';
    String targetUrl = req.uri.queryParameters['url'] ?? '';

    if (targetUrl.isEmpty && videoId.isNotEmpty) {
      targetUrl = _findVideoUrlInState(videoId, friendId: friendId);
    }

    if (targetUrl.isEmpty) {
      req.response.statusCode = HttpStatus.notFound;
      req.response.write('Video URL bulunamadı');
      await req.response.close();
      return;
    }

    await _proxyRemoteStream(req, targetUrl);
  }

  Future<void> _handleMediaProxy(HttpRequest req) async {
    final targetUrl = req.uri.queryParameters['url'] ?? '';
    if (targetUrl.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    await _proxyRemoteStream(req, targetUrl);
  }

  String _findVideoUrlInState(String videoId, {String friendId = ''}) {
    final repostsMap = state['reposts'] as Map<String, dynamic>;

    if (friendId.isNotEmpty && repostsMap[friendId] is List) {
      for (final item in (repostsMap[friendId] as List)) {
        if (item is Map && item['id']?.toString() == videoId) {
          final v = item['video'] as Map?;
          final url =
              (v?['playAddr'] ?? v?['downloadAddr'] ?? '').toString();
          if (url.isNotEmpty) return url;
        }
      }
    }

    for (final list in repostsMap.values) {
      if (list is List) {
        for (final item in list) {
          if (item is Map && item['id']?.toString() == videoId) {
            final v = item['video'] as Map?;
            final url =
                (v?['playAddr'] ?? v?['downloadAddr'] ?? '').toString();
            if (url.isNotEmpty) return url;
          }
        }
      }
    }
    return '';
  }

  Future<void> _proxyRemoteStream(HttpRequest req, String targetUrl) async {
    final Uri uri;
    try {
      uri = Uri.parse(targetUrl);
    } catch (_) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    if (!_isAllowedTikTokMediaUrl(uri)) {
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }

    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);
    try {
      final upstreamReq = await client.getUrl(uri);
      upstreamReq.followRedirects = false;

      upstreamReq.headers.set('Referer', 'https://www.tiktok.com/');
      upstreamReq.headers.set('Origin', 'https://www.tiktok.com');
      upstreamReq.headers.set('User-Agent', state['userAgent'].toString());

      final cookies = state['cookiesHeader'].toString();
      if (cookies.isNotEmpty) {
        upstreamReq.headers.set('Cookie', cookies);
      }

      final rangeHeader = req.headers.value('range');
      if (rangeHeader != null) {
        upstreamReq.headers.set('Range', rangeHeader);
      }

      final upstreamRes = await upstreamReq.close();
      req.response.statusCode = upstreamRes.statusCode;

      for (final headerName in [
        'content-type',
        'content-length',
        'content-range',
        'accept-ranges',
      ]) {
        final val = upstreamRes.headers.value(headerName);
        if (val != null) {
          req.response.headers.set(headerName, val);
        }
      }

      await upstreamRes.pipe(req.response);
    } catch (e) {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    } finally {
      client.close(force: false);
    }
  }

  Future<void> _serveStatic(HttpRequest req) async {
    String relPath = req.uri.path;
    if (relPath == '/' || relPath.isEmpty) {
      relPath = '/index.html';
    }
    // Dizin dışına çıkmayı engelle
    final normalized = Uri.decodeComponent(relPath);
    if (normalized.contains('..') || normalized.contains('\\')) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final safePath = normalized.replaceAll('/', Platform.pathSeparator);
    final file = File('${publicDir.path}$safePath');

    if (!file.existsSync()) {
      req.response.statusCode = HttpStatus.notFound;
      req.response.write('Sayfa bulunamadı: $relPath');
      await req.response.close();
      return;
    }

    final ext = file.path.split('.').last.toLowerCase();
    final contentType = switch (ext) {
      'html' => 'text/html; charset=utf-8',
      'css' => 'text/css; charset=utf-8',
      'js' => 'application/javascript; charset=utf-8',
      'json' => 'application/json; charset=utf-8',
      'svg' => 'image/svg+xml',
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'ico' => 'image/x-icon',
      _ => 'application/octet-stream',
    };

    req.response.headers.set('Content-Type', contentType);
    req.response.headers.set('Cache-Control', 'no-cache');
    await file.openRead().pipe(req.response);
  }

  Future<Map<String, dynamic>> _readJsonBody(HttpRequest req) async {
    final content = await utf8.decoder.bind(req).join();
    if (content.trim().isEmpty) return {};
    return jsonDecode(content) as Map<String, dynamic>;
  }

  void _sendJson(HttpRequest req, Map<String, dynamic> data,
      {int status = 200}) {
    req.response.statusCode = status;
    req.response.headers
        .set('Content-Type', 'application/json; charset=utf-8');
    req.response.write(jsonEncode(data));
    req.response.close();
  }
}

/// Chrome / Edge Tarayıcısını Başlatan ve Chrome DevTools Protocol (CDP)
/// WebSocket Üzerinden Yöneten Sınıf
class CDPController {
  final int port;
  WebSocket? _ws;
  Process? _browserProcess;
  int _msgId = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pendingCalls = {};
  final Map<String, String> _trackedNetworkRequests = {};

  void Function(String url, Map<String, dynamic> json)? onNetworkJson;

  CDPController({required this.port});

  Future<bool> isBrowserRunning() async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(milliseconds: 900);
    try {
      final req =
          await client.getUrl(Uri.parse('http://127.0.0.1:$port/json/version'));
      final res = await req.close();
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  String? _findInstalledBrowserExecutable() {
    final envBin = Platform.environment['CHROME_BIN'] ?? '';
    if (envBin.isNotEmpty && File(envBin).existsSync()) {
      return envBin;
    }

    if (!Platform.isWindows) {
      const linuxCandidates = [
        '/usr/bin/chromium',
        '/usr/bin/chromium-browser',
        '/usr/bin/google-chrome',
        '/usr/bin/google-chrome-stable',
      ];
      for (final path in linuxCandidates) {
        if (File(path).existsSync()) return path;
      }
      return null;
    }

    final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
    final programFiles =
        Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
    final programFilesX86 =
        Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';

    final candidates = [
      '$programFiles\\Google\\Chrome\\Application\\chrome.exe',
      '$programFilesX86\\Google\\Chrome\\Application\\chrome.exe',
      if (localAppData.isNotEmpty)
        '$localAppData\\Google\\Chrome\\Application\\chrome.exe',
      '$programFilesX86\\Microsoft\\Edge\\Application\\msedge.exe',
      '$programFiles\\Microsoft\\Edge\\Application\\msedge.exe',
      if (localAppData.isNotEmpty)
        '$localAppData\\Microsoft\\Edge\\Application\\msedge.exe',
      '$programFiles\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
    ];

    for (final path in candidates) {
      if (File(path).existsSync()) {
        return path;
      }
    }
    return null;
  }

  Future<void> ensureBrowserAndConnect({
    required String sessionDir,
    String initialUrl = 'https://www.tiktok.com/',
    bool bringToFront = false,
  }) async {
    final alreadyRunning = await isBrowserRunning();
    final exe = _findInstalledBrowserExecutable();
    if (exe == null) {
      throw Exception(
          'Sistemde Google Chrome, Chromium veya Microsoft Edge bulunamadı.');
    }

    if (!alreadyRunning) {
      if (Platform.isWindows) {
        print('[Tarayıcı] Görünür pencerede başlatılıyor: $exe');
        // Windows'ta Dart ProcessStartMode.detached pencereyi SW_HIDE (gizli)
        // başlattığı için PowerShell Start-Process -WindowStyle Normal kullanıyoruz.
        final psCommand = '''
\$argsList = @(
  '--remote-debugging-port=$port',
  '--user-data-dir="$sessionDir"',
  '--no-first-run',
  '--no-default-browser-check',
  '--disable-blink-features=AutomationControlled',
  '--window-size=1150,820',
  '--new-window',
  '$initialUrl'
)
Start-Process -FilePath '$exe' -ArgumentList \$argsList -WindowStyle Normal
''';
        await Process.run(
          'powershell',
          ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psCommand],
        );
      } else {
        final hasDisplay =
            (Platform.environment['DISPLAY'] ?? '').isNotEmpty;
        print('[Tarayıcı] Linux/Sunucu modunda başlatılıyor: $exe');
        _browserProcess = await Process.start(
          exe,
          [
            '--remote-debugging-port=$port',
            '--user-data-dir=$sessionDir',
            '--no-first-run',
            '--no-default-browser-check',
            '--no-sandbox',
            '--disable-dev-shm-usage',
            '--disable-gpu',
            '--disable-blink-features=AutomationControlled',
            '--window-size=1150,820',
            if (!hasDisplay) '--headless=new',
            initialUrl,
          ],
          mode: ProcessStartMode.detached,
        );
      }

      // CDP portunun hazır olmasını bekle
      for (int i = 0; i < 25; i++) {
        await Future.delayed(const Duration(milliseconds: 400));
        if (await isBrowserRunning()) break;
      }
    }

    // Bağlantıyı yenile
    await ensureConnected(
      sessionDir: sessionDir,
      forceReconnect: bringToFront,
    );

    if (bringToFront) {
      try {
        final currentUrl = await evaluateJs('window.location.href');
        if (currentUrl.isEmpty ||
            currentUrl == 'about:blank' ||
            !currentUrl.contains('tiktok.com')) {
          await navigate(initialUrl);
        }
        // Pencere minimize edilmişse normal duruma getir ve öne çıkar
        final winInfo = await sendCommand('Browser.getWindowForTarget', {});
        final winResult = winInfo['result'] as Map<String, dynamic>?;
        final windowId = winResult?['windowId'];
        if (windowId != null) {
          await sendCommand('Browser.setWindowBounds', {
            'windowId': windowId,
            'bounds': {'windowState': 'normal'},
          });
        }
        await sendCommand('Page.bringToFront', {});

        if (Platform.isWindows) {
          await Process.run('powershell', [
            '-NoProfile',
            '-Command',
            "(New-Object -ComObject WScript.Shell).AppActivate('TikTok') | Out-Null"
          ]);
        }
      } catch (e) {
        print('[Uyarı] Pencere öne getirilirken hata: $e');
      }
    }
  }

  Future<void> ensureConnected({
    required String sessionDir,
    bool forceReconnect = false,
  }) async {
    if (!forceReconnect && _ws != null && _ws!.readyState == WebSocket.open) {
      return;
    }
    if (forceReconnect && _ws != null) {
      try {
        await _ws!.close();
      } catch (_) {}
      _ws = null;
    }

    if (!await isBrowserRunning()) {
      await ensureBrowserAndConnect(sessionDir: sessionDir);
      return;
    }

    final client = HttpClient();
    try {
      final req =
          await client.getUrl(Uri.parse('http://127.0.0.1:$port/json/list'));
      final res = await req.close();
      final body = await utf8.decoder.bind(res).join();
      final targets = jsonDecode(body) as List;

      Map<String, dynamic>? pageTarget;
      for (final t in targets) {
        if (t is Map<String, dynamic> && t['type'] == 'page') {
          final url = (t['url'] ?? '').toString();
          if (url.contains('tiktok.com')) {
            pageTarget = t;
            break;
          }
          pageTarget ??= t;
        }
      }

      if (pageTarget == null) {
        // Yeni sekme aç
        final newReq = await client.putUrl(Uri.parse(
            'http://127.0.0.1:$port/json/new?https://www.tiktok.com'));
        final newRes = await newReq.close();
        final newBody = await utf8.decoder.bind(newRes).join();
        pageTarget = jsonDecode(newBody) as Map<String, dynamic>;
      }

      final wsUrl = pageTarget['webSocketDebuggerUrl']?.toString();
      if (wsUrl == null || wsUrl.isEmpty) {
        throw Exception('CDP WebSocket adresi alınamadı.');
      }

      _ws = await WebSocket.connect(wsUrl);
      _ws!.listen(
        _onWsMessage,
        onDone: () {
          _ws = null;
        },
        onError: (_) {
          _ws = null;
        },
      );

      await sendCommand('Network.enable', {});
      // Yanlışlıkla takip etme, beğenme, yorum veya profil görüntüleme bildirimi gitmesini ağ seviyesinde engelle
      await sendCommand('Network.setBlockedURLs', {
        'urls': [
          '*://*.tiktok.com/api/commit/follow/*',
          '*://*.tiktok.com/api/commit/item/digg/*',
          '*://*.tiktok.com/api/comment/publish*',
          '*://*.tiktok.com/*profile/view*',
          '*://*.tiktok.com/*profile_view*',
        ],
      });
      await sendCommand('Page.enable', {});
      await sendCommand('Runtime.enable', {});
    } finally {
      client.close(force: false);
    }
  }

  void _onWsMessage(dynamic rawMessage) {
    try {
      final msg = jsonDecode(rawMessage.toString()) as Map<String, dynamic>;

      if (msg.containsKey('id')) {
        final id = msg['id'] as int;
        final completer = _pendingCalls.remove(id);
        if (completer != null && !completer.isCompleted) {
          completer.complete(msg);
        }
        return;
      }

      final method = msg['method']?.toString() ?? '';
      final params = (msg['params'] as Map<String, dynamic>?) ?? {};

      if (method == 'Network.responseReceived') {
        final requestId = params['requestId']?.toString() ?? '';
        final response = (params['response'] as Map<String, dynamic>?) ?? {};
        final url = response['url']?.toString() ?? '';

        if (requestId.isNotEmpty &&
            (url.contains('/api/repost/item_list') ||
                url.contains('/api/user/list') ||
                url.contains('/api/relation/following/list') ||
                url.contains('/api/relation/friend/list'))) {
          _trackedNetworkRequests[requestId] = url;
        }
      } else if (method == 'Network.loadingFinished') {
        final requestId = params['requestId']?.toString() ?? '';
        final trackedUrl = _trackedNetworkRequests.remove(requestId);
        if (trackedUrl != null) {
          _fetchInterceptedResponseBody(requestId, trackedUrl);
        }
      }
    } catch (_) {}
  }

  Future<void> _fetchInterceptedResponseBody(
    String requestId,
    String url,
  ) async {
    try {
      final res =
          await sendCommand('Network.getResponseBody', {'requestId': requestId});
      final result = res['result'] as Map<String, dynamic>?;
      if (result == null) return;

      String bodyStr = (result['body'] ?? '').toString();
      if (bodyStr.isEmpty) return;

      if (result['base64Encoded'] == true) {
        bodyStr = utf8.decode(base64.decode(bodyStr));
      }

      final jsonMap = jsonDecode(bodyStr);
      if (jsonMap is Map<String, dynamic> && onNetworkJson != null) {
        onNetworkJson!(url, jsonMap);
      }
    } catch (_) {}
  }

  Future<Map<String, dynamic>> sendCommand(
    String method,
    Map<String, dynamic> params,
  ) async {
    if (_ws == null || _ws!.readyState != WebSocket.open) {
      throw Exception('CDP WebSocket bağlı değil.');
    }

    final id = _msgId++;
    final completer = Completer<Map<String, dynamic>>();
    _pendingCalls[id] = completer;

    _ws!.add(jsonEncode({
      'id': id,
      'method': method,
      'params': params,
    }));

    return await completer.future.timeout(
      const Duration(seconds: 12),
      onTimeout: () {
        _pendingCalls.remove(id);
        return <String, dynamic>{};
      },
    );
  }

  Future<void> navigate(String url) async {
    await sendCommand('Page.navigate', {'url': url});
  }

  Future<String> evaluateJs(String expression) async {
    final res = await sendCommand('Runtime.evaluate', {
      'expression': expression,
      'returnByValue': true,
      'awaitPromise': true,
    });
    final result = res['result'] as Map<String, dynamic>?;
    final inner = result?['result'] as Map<String, dynamic>?;
    if (inner == null) return '';
    final val = inner['value'];
    return val == null ? '' : val.toString();
  }

  Future<void> dispatchClick(double x, double y) async {
    await sendCommand('Input.dispatchMouseEvent', {
      'type': 'mouseMoved',
      'x': x,
      'y': y,
    });
    await sendCommand('Input.dispatchMouseEvent', {
      'type': 'mousePressed',
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': 1,
    });
    await sendCommand('Input.dispatchMouseEvent', {
      'type': 'mouseReleased',
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': 1,
    });
  }

  Future<void> dispatchKey(String key) async {
    final keyMap = <String, Map<String, dynamic>>{
      'Backspace': {'key': 'Backspace', 'code': 'Backspace', 'keyCode': 8},
      'Enter': {'key': 'Enter', 'code': 'Enter', 'keyCode': 13},
      'Tab': {'key': 'Tab', 'code': 'Tab', 'keyCode': 9},
      'Escape': {'key': 'Escape', 'code': 'Escape', 'keyCode': 27},
      'ArrowLeft': {'key': 'ArrowLeft', 'code': 'ArrowLeft', 'keyCode': 37},
      'ArrowUp': {'key': 'ArrowUp', 'code': 'ArrowUp', 'keyCode': 38},
      'ArrowRight': {'key': 'ArrowRight', 'code': 'ArrowRight', 'keyCode': 39},
      'ArrowDown': {'key': 'ArrowDown', 'code': 'ArrowDown', 'keyCode': 40},
    };

    if (keyMap.containsKey(key)) {
      final info = keyMap[key]!;
      await sendCommand('Input.dispatchKeyEvent', {
        'type': 'rawKeyDown',
        'key': info['key'],
        'code': info['code'],
        'windowsVirtualKeyCode': info['keyCode'],
        'nativeVirtualKeyCode': info['keyCode'],
      });
      if (key == 'Enter') {
        await sendCommand('Input.dispatchKeyEvent', {
          'type': 'char',
          'text': '\r',
          'unmodifiedText': '\r',
        });
      }
      await sendCommand('Input.dispatchKeyEvent', {
        'type': 'keyUp',
        'key': info['key'],
        'code': info['code'],
        'windowsVirtualKeyCode': info['keyCode'],
        'nativeVirtualKeyCode': info['keyCode'],
      });
    } else if (key.isNotEmpty) {
      await sendCommand('Input.insertText', {'text': key});
    }
  }

  Future<List<Map<String, dynamic>>> getCookies(List<String> urls) async {
    final res = await sendCommand('Network.getCookies', {'urls': urls});
    final result = res['result'] as Map<String, dynamic>?;
    final cookies = result?['cookies'];
    if (cookies is List) {
      return cookies.whereType<Map<String, dynamic>>().toList();
    }
    return [];
  }

  Future<void> closeBrowser() async {
    try {
      await sendCommand('Browser.close', {});
    } catch (_) {}
    try {
      await _ws?.close();
    } catch (_) {}
    _ws = null;
    try {
      _browserProcess?.kill();
    } catch (_) {}
    _browserProcess = null;
  }
}

