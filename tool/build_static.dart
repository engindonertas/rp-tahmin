import 'dart:convert';
import 'dart:io';

/// RP Tahmin — Statik Yayın Derleyicisi
///
/// `data/state.json` içindeki yerel verilerden, internete konulabilecek
/// güvenli bir `dist/` klasörü üretir:
///   * TikTok oturum çerezleri, secUid, User-Agent gibi hassas veriler ASLA kopyalanmaz.
///   * Yalnızca en az 1 repostu olan (seçili) arkadaşlar dahil edilir.
///   * Süresi dolan imzalı CDN video/fotoğraf linkleri çıkarılır; oyun sürümü
///     videoları TikTok'un resmi embed oynatıcısıyla gösterir.
///   * Arama motorlarının siteyi indekslemesi engellenir (noindex + robots.txt).
///
/// Kullanım:  dart run tool/build_static.dart [--all]
///   --all : Sadece seçili arkadaşları değil, repostu olan herkesi dahil eder.
void main(List<String> args) async {
  final includeAll = args.contains('--all');
  final root = Directory.current;
  final sep = Platform.pathSeparator;

  final stateFile = File('${root.path}${sep}data${sep}state.json');
  if (!stateFile.existsSync()) {
    stderr.writeln('HATA: data/state.json bulunamadı. Önce yerel sunucuda '
        'arkadaşlarınızın repostlarını çekin.');
    exit(1);
  }

  final state =
      jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
  final friends = (state['friends'] as Map<String, dynamic>?) ?? {};
  final reposts = (state['reposts'] as Map<String, dynamic>?) ?? {};

  final outFriends = <String, dynamic>{};
  final outReposts = <String, dynamic>{};
  var totalItems = 0;

  for (final entry in friends.entries) {
    final f = entry.value as Map<String, dynamic>;
    final list = reposts[entry.key];
    if (list is! List || list.isEmpty) continue;
    if (!includeAll && f['selected'] != true) continue;

    final items = <Map<String, dynamic>>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final id = (raw['id'] ?? '').toString();
      if (!RegExp(r'^\d+$').hasMatch(id)) continue;
      final author = (raw['author'] as Map?) ?? {};
      items.add({
        'id': id,
        'desc': (raw['desc'] ?? '').toString(),
        'author': {
          'uniqueId': (author['uniqueId'] ?? '').toString(),
          'nickname': (author['nickname'] ?? '').toString(),
        },
        'isPhotoPost': raw['isPhotoPost'] == true,
        'permalink': (raw['permalink'] ?? '').toString(),
      });
    }
    if (items.isEmpty) continue;

    outFriends[entry.key] = {
      'uniqueId': (f['uniqueId'] ?? entry.key).toString(),
      'nickname': (f['nickname'] ?? entry.key).toString(),
      'avatar': (f['avatar'] ?? '').toString(),
    };
    outReposts[entry.key] = items;
    totalItems += items.length;
  }

  if (outFriends.length < 2) {
    stderr.writeln('HATA: Yayın için en az 2 arkadaşın repostu gerekli '
        '(şu an ${outFriends.length}). Yerel sunucuda arkadaş seçip repost çekin '
        'veya --all parametresini kullanın.');
    exit(1);
  }

  final gameData = {
    'version': 1,
    'exportedAt': DateTime.now().toIso8601String(),
    'friends': outFriends,
    'reposts': outReposts,
  };
  final gameDataJson = jsonEncode(gameData);

  // --- Güvenlik doğrulaması: hiçbir oturum bilgisi sızmamalı ---
  final cookies = (state['cookiesHeader'] ?? '').toString();
  final forbiddenTokens = <String>{
    'sessionid',
    'sid_tt',
    'sid_guard',
    'uid_tt',
    'msToken',
    'secUid',
    'cookiesHeader',
  };
  for (final part in cookies.split(';')) {
    final value = part.split('=').skip(1).join('=').trim();
    if (value.length >= 16) forbiddenTokens.add(value);
  }
  for (final token in forbiddenTokens) {
    if (gameDataJson.contains(token)) {
      stderr.writeln('GÜVENLİK HATASI: Çıktıda hassas veri bulundu, derleme '
          'durduruldu.');
      exit(2);
    }
  }

  // --- dist/ klasörünü hazırla ---
  final dist = Directory('${root.path}${sep}dist');
  if (dist.existsSync()) dist.deleteSync(recursive: true);
  dist.createSync(recursive: true);

  final publicDir = '${root.path}${sep}public';
  var html = await File('$publicDir${sep}index.html').readAsString();
  html = html
      .replaceFirst('href="/style.css"', 'href="style.css"')
      .replaceFirst(
        '<script src="/app.js"></script>',
        '<script>window.RP_STATIC = true;</script>\n  <script src="app.js"></script>',
      )
      .replaceFirst(
        '<meta charset="UTF-8" />',
        '<meta charset="UTF-8" />\n  <meta name="robots" content="noindex, nofollow" />\n'
            '  <meta name="referrer" content="no-referrer" />',
      );
  if (!html.contains('window.RP_STATIC')) {
    stderr.writeln('HATA: index.html beklenen yapıda değil (app.js etiketi bulunamadı).');
    exit(1);
  }

  await File('${dist.path}${sep}index.html').writeAsString(html);
  await File('$publicDir${sep}style.css')
      .copy('${dist.path}${sep}style.css');
  await File('$publicDir${sep}app.js').copy('${dist.path}${sep}app.js');
  await File('${dist.path}${sep}game-data.json').writeAsString(gameDataJson);
  await File('${dist.path}${sep}robots.txt')
      .writeAsString('User-agent: *\nDisallow: /\n');
  // Netlify ve Cloudflare Pages bu dosyayı otomatik olarak okur.
  await File('${dist.path}${sep}_headers').writeAsString('''
/*
  X-Robots-Tag: noindex, nofollow
  X-Content-Type-Options: nosniff
  Referrer-Policy: no-referrer
  X-Frame-Options: DENY
/game-data.json
  Cache-Control: no-cache
''');

  stdout.writeln('==========================================================');
  stdout.writeln('  Yayın sürümü hazır:  ${dist.path}');
  stdout.writeln('  ${outFriends.length} arkadaş, $totalItems repost dahil edildi.');
  stdout.writeln('  Oturum çerezleri / kimlik bilgileri: DAHİL EDİLMEDİ ✔');
  stdout.writeln('==========================================================');
}
