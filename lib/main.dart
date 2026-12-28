import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const port = 8765;
final isPc = !Platform.isAndroid;

void main() => runApp(MaterialApp(
      title: 'DropChat',
      debugShowCheckedModeBanner: false,
      theme: mono(Brightness.light),
      darkTheme: mono(Brightness.dark),
      home: const Chat(),
    ));

ThemeData mono(Brightness b) => ThemeData(
    colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.grey, brightness: b, dynamicSchemeVariant: DynamicSchemeVariant.monochrome));

class Chat extends StatefulWidget {
  const Chat({super.key});
  @override
  State<Chat> createState() => _ChatState();
}

class _ChatState extends State<Chat> with SingleTickerProviderStateMixin {
  late final drift = AnimationController(vsync: this, duration: const Duration(seconds: 14))..repeat(reverse: true);
  final seen = <String>{};
  Future<void> saving = Future.value();
  final input = TextEditingController();
  List<Map<String, dynamic>> msgs = [];
  final clients = <WebSocket>{};
  WebSocket? socket;
  late Directory dir;
  late SharedPreferences prefs;
  String host = '', key = '';
  List<String> ips = [];
  int ipIndex = 0;
  double? progress;
  String? error;
  bool ready = false;

  @override
  void initState() {
    super.initState();
    start();
  }

  Future<void> start() async {
    try {
      prefs = await SharedPreferences.getInstance();
      final base = isPc ? await getApplicationDocumentsDirectory() : (await getExternalStorageDirectory())!;
      dir = await Directory('${base.path}/DropChat').create(recursive: true);
      key = prefs.getString('key') ?? '';
      host = prefs.getString('host') ?? '';
      if (isPc) {
        await serve();
      } else {
        connect();
      }
    } catch (e) {
      error = 'Не удалось запустить: $e';
    }
    setState(() => ready = true);
  }

  // ---------- Компьютер: сервер и хранилище ----------
  Future<void> serve() async {
    if (key.isEmpty) {
      final r = Random.secure();
      key = List.generate(16, (_) => r.nextInt(16).toRadixString(16)).join();
      await prefs.setString('key', key);
    }
    final log = File('${dir.path}/history.json');
    if (await log.exists()) {
      msgs = List<Map<String, dynamic>>.from(jsonDecode(await log.readAsString()));
    }
    final list = await NetworkInterface.list(type: InternetAddressType.IPv4);
    ips = [for (final i in list) for (final a in i.addresses) a.address];
    ips.sort((a, b) => (b.startsWith('192.168.') ? 1 : 0) - (a.startsWith('192.168.') ? 1 : 0));
    final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    server.listen(handle);
  }

  Future<void> handle(HttpRequest q) async {
    final p = q.uri.queryParameters;
    try {
      if (p['k'] != key) {
        q.response.statusCode = 403;
      } else if (q.uri.path == '/ws') {
        final ws = await WebSocketTransformer.upgrade(q);
        ws.pingInterval = const Duration(seconds: 5);
        clients.add(ws);
        ws.add(jsonEncode(msgs));
        setState(() {});
        ws.listen((d) => add('phone', text: d as String),
            onDone: () => setState(() => clients.remove(ws)), onError: (_) {});
        return;
      } else if (q.uri.path == '/upload') {
        final name = safe(p['name'] ?? 'file');
        final file = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$name');
        try {
          await q.cast<List<int>>().pipe(file.openWrite());
          if (await file.length() != q.contentLength) throw const HttpException('обрыв');
        } catch (_) {
          if (await file.exists()) await file.delete();
          rethrow;
        }
        await add('phone', text: name, file: file);
      } else if (q.uri.path == '/file') {
        final m = msgs.firstWhere((m) => m['id'] == p['id']);
        final file = File('${dir.path}/${m['file']}');
        q.response.contentLength = await file.length();
        await q.response.addStream(file.openRead());
      } else {
        q.response.statusCode = 404;
      }
    } catch (_) {
      try {
        q.response.statusCode = 500;
      } catch (_) {}
    }
    try {
      await q.response.close();
    } catch (_) {}
  }

  Future<void> add(String from, {required String text, File? file}) async {
    setState(() => msgs.add({
          'id': '${DateTime.now().microsecondsSinceEpoch}',
          'from': from,
          'text': text,
          if (file != null) 'file': file.uri.pathSegments.last,
        }));
    final data = jsonEncode(msgs);
    for (final c in clients) {
      c.add(data);
    }
    saving = saving.then((_) async {
      final tmp = File('${dir.path}/history.tmp');
      await tmp.writeAsString(data, flush: true);
      await tmp.rename('${dir.path}/history.json');
    }).catchError((e) => toast('История не сохранена: $e'));
    await saving;
  }

  // ---------- Телефон ----------
  Uri url(String path, [Map<String, String> extra = const {}]) =>
      Uri.parse('http://$host:$port$path').replace(queryParameters: {'k': key, ...extra});

  Future<void> connect() async {
    while (mounted) {
      if (host.isNotEmpty) {
        final target = '$host|$key';
        try {
          final ws = await WebSocket.connect(url('/ws').toString().replaceFirst('http', 'ws'))
              .timeout(const Duration(seconds: 4));
          ws.pingInterval = const Duration(seconds: 5);
          if (target == '$host|$key') {
            setState(() => socket = ws);
            await for (final d in ws) {
              setState(() => msgs = List<Map<String, dynamic>>.from(jsonDecode(d as String)));
            }
          }
          ws.close();
        } catch (_) {}
        if (mounted) setState(() => socket = null);
      }
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  Future<void> pair(String code) async {
    final parts = code.trim().split('|');
    if (parts.length != 2) return toast('Это не код DropChat');
    setState(() {
      host = parts[0];
      key = parts[1];
    });
    await prefs.setString('host', host);
    await prefs.setString('key', key);
    socket?.close();
  }

  // ---------- Действия ----------
  String safe(String s) => s.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_');

  void toast(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  void send() {
    final t = input.text.trim();
    if (t.isEmpty) return;
    if (isPc) {
      add('pc', text: t);
    } else {
      if (socket == null) return toast('Нет связи с компьютером');
      socket!.add(t);
    }
    input.clear();
  }

  Future<void> transfer(Stream<List<int>> from, IOSink to, int total) async {
    var done = 0, shown = 0;
    await to.addStream(from.map((chunk) {
      done += chunk.length;
      final percent = total > 0 ? done * 100 ~/ total : 0;
      if (percent != shown) setState(() => progress = (shown = percent) / 100);
      return chunk;
    }));
  }

  Future<void> attach() async {
    if (!isPc && socket == null) return toast('Нет связи с компьютером');
    final picked = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (picked == null) return;
    final http = HttpClient();
    try {
      for (final f in picked.files) {
        final source = File(f.path!);
        final size = await source.length();
        setState(() => progress = 0);
        if (isPc) {
          final copy = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}_${safe(f.name)}');
          final sink = copy.openWrite();
          try {
            await transfer(source.openRead(), sink, size);
          } finally {
            await sink.close();
          }
          await copy.length() == size ? await add('pc', text: f.name, file: copy) : toast('Ошибка копирования');
        } else {
          final q = await http.postUrl(url('/upload', {'name': f.name}));
          q.contentLength = size;
          await transfer(source.openRead(), q, size);
          final r = await q.close();
          await r.drain();
          if (r.statusCode != 200) throw const HttpException('отказ');
        }
      }
    } catch (e) {
      toast('Файл не отправлен: $e');
    } finally {
      http.close();
      setState(() => progress = null);
    }
  }

  Future<void> open(Map<String, dynamic> m) async {
    final file = File('${dir.path}/${m['file']}');
    final http = HttpClient();
    try {
      if (!isPc && !await file.exists()) {
        if (progress != null) return toast('Дождитесь конца передачи');
        setState(() => progress = 0);
        final r = await (await http.getUrl(url('/file', {'id': m['id']}))).close();
        if (r.statusCode != 200) throw const HttpException('файл недоступен');
        final part = File('${file.path}.part');
        final sink = part.openWrite();
        try {
          await transfer(r, sink, r.contentLength);
        } finally {
          await sink.close();
        }
        if (await part.length() != r.contentLength) throw const HttpException('обрыв связи');
        await part.rename(file.path);
        setState(() => progress = null);
      }
      if (isPc) {
        await Process.run('explorer', ['/select,', file.path.replaceAll('/', '\\')]);
      } else {
        final res = await OpenFilex.open(file.path);
        if (res.type != ResultType.done) toast('Нечем открыть этот файл');
      }
    } catch (e) {
      setState(() => progress = null);
      toast('Не получилось: $e');
    } finally {
      http.close();
    }
  }

  // ---------- Экран ----------
  bool get dark => Theme.of(context).brightness == Brightness.dark;

  Widget glass(Widget child, {double radius = 28, EdgeInsets padding = const EdgeInsets.all(8)}) => ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Container(
              padding: padding,
              decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(radius),
                  border: Border.all(color: Colors.white.withValues(alpha: dark ? .16 : .7)),
                  gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [
                    Colors.white.withValues(alpha: dark ? .16 : .62),
                    Colors.white.withValues(alpha: dark ? .05 : .30),
                  ])),
              child: Material(type: MaterialType.transparency, child: child))));

  Widget background() => RepaintBoundary(
      child: AnimatedBuilder(
          animation: drift,
          builder: (_, __) {
            final t = MediaQuery.of(context).disableAnimations ? 0.0 : Curves.easeInOut.transform(drift.value);
            Widget blob(Color c, double x, double y) => Align(
                alignment: Alignment(x, y),
                child: Container(
                    width: 520,
                    height: 520,
                    decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: RadialGradient(colors: [c.withValues(alpha: .7), c.withValues(alpha: 0)]))));
            return ColoredBox(
                color: dark ? Colors.black : const Color(0xFFF2F2F2),
                child: Stack(children: [
                  blob((dark ? const Color(0xFF6E6E6E) : const Color(0xFFFFFFFF)), -1.4 + t, -1),
                  blob((dark ? const Color(0xFF4A4A4A) : const Color(0xFF9E9E9E)), 1.4 - t, -.2 + t * .5),
                  blob((dark ? const Color(0xFF8A8A8A) : const Color(0xFFC4C4C4)), -.8 + t * 1.4, 1.2 - t * .3),
                ]));
          }));

  void showPairing() {
    showGeneralDialog(
        context: context,
        barrierDismissible: true,
        barrierLabel: 'Закрыть',
        transitionDuration: const Duration(milliseconds: 350),
        transitionBuilder: (_, a, __, child) => FadeTransition(
            opacity: a,
            child: ScaleTransition(
                scale: Tween(begin: .9, end: 1.0).animate(CurvedAnimation(parent: a, curve: Curves.easeOutBack)),
                child: child)),
        pageBuilder: (ctx, _, __) => Center(
            child: SingleChildScrollView(
                child: StatefulBuilder(builder: (ctx, redraw) {
              final code = ips.isEmpty ? '' : '${ips[ipIndex]}|$key';
              return glass(
                  SizedBox(
                      width: 280,
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text(code.isEmpty ? 'Компьютер не подключён к сети' : 'Отсканируйте телефоном',
                            style: Theme.of(ctx).textTheme.titleMedium),
                        const SizedBox(height: 16),
                        if (code.isNotEmpty) QrImageView(data: code, size: 240, backgroundColor: Colors.white),
                        if (code.isNotEmpty) SelectableText(code),
                        if (ips.length > 1)
                          TextButton(
                              onPressed: () => redraw(() => ipIndex = (ipIndex + 1) % ips.length),
                              child: const Text('Другой адрес')),
                        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Закрыть')),
                      ])),
                  padding: const EdgeInsets.all(24));
            }))));
  }

  Future<void> scan() async {
    final code = await Navigator.push<String>(context, MaterialPageRoute(builder: (ctx) {
      var found = false;
      return Scaffold(
          appBar: AppBar(title: const Text('Наведите на QR-код')),
          body: MobileScanner(onDetect: (c) {
            final v = c.barcodes.firstOrNull?.rawValue;
            if (!found && v != null) {
              found = true;
              Navigator.pop(ctx, v);
            }
          }));
    }));
    if (code != null) await pair(code);
  }

  Widget bubble(Map<String, dynamic> m) {
    final mine = m['from'] == (isPc ? 'pc' : 'phone');
    final color = mine ? (dark ? Colors.black : Colors.white) : null;
    final radius = BorderRadius.circular(22).copyWith(
        bottomRight: mine ? const Radius.circular(6) : null, bottomLeft: mine ? null : const Radius.circular(6));
    return TweenAnimationBuilder<double>(
        key: ValueKey(m['id']),
        tween: Tween(begin: seen.add(m['id']) ? 0.0 : 1.0, end: 1.0),
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOutBack,
        builder: (_, v, child) => Opacity(
            opacity: v.clamp(0.0, 1.0),
            child: Transform.scale(
                scale: .85 + .15 * v, alignment: mine ? Alignment.bottomRight : Alignment.bottomLeft, child: child)),
        child: Align(
            alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
                constraints: const BoxConstraints(maxWidth: 420),
                margin: const EdgeInsets.symmetric(vertical: 4),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                    borderRadius: radius,
                    border: Border.all(color: Colors.white.withValues(alpha: dark ? .18 : .7)),
                    color: mine
                        ? (dark ? Colors.white : Colors.black).withValues(alpha: .85)
                        : Colors.white.withValues(alpha: dark ? .12 : .65)),
                child: m['file'] == null
                    ? SelectableText(m['text'], style: TextStyle(color: color))
                    : InkWell(
                        onTap: () => open(m),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.insert_drive_file_rounded, color: color),
                          const SizedBox(width: 10),
                          Flexible(child: Text(m['text'], style: TextStyle(color: color))),
                        ]))))));
  }

  @override
  Widget build(BuildContext context) {
    if (!ready) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final online = isPc ? clients.isNotEmpty : socket != null;
    final status = isPc
        ? (online ? 'Телефон подключён' : 'Телефон не подключён')
        : (online ? 'Подключено' : 'Нет связи с компьютером');
    return Scaffold(
        body: Stack(children: [
      Positioned.fill(child: background()),
      SafeArea(
          child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(children: [
                glass(
                    Row(children: [
                      const SizedBox(width: 10),
                      AnimatedContainer(
                          duration: const Duration(milliseconds: 400),
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: online ? (dark ? Colors.white : Colors.black) : Colors.transparent,
                              border: Border.all(color: dark ? Colors.white : Colors.black, width: 2))),
                      const SizedBox(width: 12),
                      Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('DropChat', style: Theme.of(context).textTheme.titleLarge),
                        Text(error ?? status, style: Theme.of(context).textTheme.bodySmall),
                      ])),
                      IconButton.filledTonal(
                          tooltip: 'Подключить телефон',
                          onPressed: isPc ? showPairing : scan,
                          icon: Icon(isPc ? Icons.qr_code_rounded : Icons.qr_code_scanner_rounded)),
                    ])),
                Expanded(
                    child: msgs.isEmpty
                        ? const Center(child: Text('Напишите сообщение или прикрепите файл'))
                        : ListView.builder(
                            reverse: true,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            itemCount: msgs.length,
                            findChildIndexCallback: (k) {
                              final i = msgs.indexWhere((m) => m['id'] == (k as ValueKey).value);
                              return i < 0 ? null : msgs.length - 1 - i;
                            },
                            itemBuilder: (_, i) => bubble(msgs[msgs.length - 1 - i]))),
                if (progress != null)
                  Padding(
                      padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                      child: TweenAnimationBuilder<double>(
                          tween: Tween(end: progress!),
                          duration: const Duration(milliseconds: 200),
                          builder: (_, v, __) => LinearProgressIndicator(
                              value: v, minHeight: 6, borderRadius: BorderRadius.circular(3)))),
                glass(Row(children: [
                  IconButton(
                      onPressed: progress == null ? attach : null, icon: const Icon(Icons.add_rounded, size: 28)),
                  Expanded(
                      child: TextField(
                          controller: input,
                          onSubmitted: (_) => send(),
                          decoration: const InputDecoration(hintText: 'Сообщение', border: InputBorder.none))),
                  IconButton.filled(onPressed: send, icon: const Icon(Icons.arrow_upward_rounded)),
                ])),
              ]))),
    ]));
  }

  @override
  void dispose() {
    drift.dispose();
    super.dispose();
  }
}
