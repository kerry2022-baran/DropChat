import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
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
      theme: ThemeData(colorSchemeSeed: const Color(0xFF2F5BEA)),
      darkTheme: ThemeData(colorSchemeSeed: const Color(0xFF2F5BEA), brightness: Brightness.dark),
      home: const Chat(),
    ));

class Chat extends StatefulWidget {
  const Chat({super.key});
  @override
  State<Chat> createState() => _ChatState();
}

class _ChatState extends State<Chat> {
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
    await File('${dir.path}/history.json').writeAsString(data, flush: true);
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
          await transfer(source.openRead(), copy.openWrite()..done.ignore(), size);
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
  void showPairing() {
    showDialog(
        context: context,
        builder: (ctx) => StatefulBuilder(builder: (ctx, redraw) {
              if (ips.isEmpty) return const AlertDialog(content: Text('Компьютер не подключён к сети'));
              final code = '${ips[ipIndex]}|$key';
              return AlertDialog(
                title: const Text('Отсканируйте телефоном'),
                content: SizedBox(
                    width: 280,
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      QrImageView(data: code, size: 240, backgroundColor: Colors.white),
                      SelectableText(code),
                    ])),
                actions: [
                  if (ips.length > 1)
                    TextButton(
                        onPressed: () => redraw(() => ipIndex = (ipIndex + 1) % ips.length),
                        child: const Text('Другой адрес')),
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Закрыть')),
                ],
              );
            }));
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

  @override
  Widget build(BuildContext context) {
    if (!ready) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final colors = Theme.of(context).colorScheme;
    final status = isPc
        ? (clients.isEmpty ? 'Телефон не подключён' : 'Телефон подключён')
        : (socket == null ? 'Нет связи с компьютером' : 'Подключено');
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('DropChat'),
          Text(error ?? status, style: Theme.of(context).textTheme.bodySmall),
        ]),
        actions: [
          IconButton(
              tooltip: 'Подключить телефон',
              onPressed: isPc ? showPairing : scan,
              icon: Icon(isPc ? Icons.qr_code : Icons.qr_code_scanner)),
        ],
      ),
      body: SafeArea(
          child: Column(children: [
        Expanded(
            child: ListView.builder(
                reverse: true,
                padding: const EdgeInsets.all(12),
                itemCount: msgs.length,
                itemBuilder: (_, i) {
                  final m = msgs[msgs.length - 1 - i];
                  final mine = m['from'] == (isPc ? 'pc' : 'phone');
                  return Align(
                      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                          constraints: const BoxConstraints(maxWidth: 420),
                          margin: const EdgeInsets.symmetric(vertical: 3),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                              color: mine ? colors.primaryContainer : colors.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(16)),
                          child: m['file'] == null
                              ? SelectableText(m['text'])
                              : InkWell(
                                  onTap: () => open(m),
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    const Icon(Icons.insert_drive_file),
                                    const SizedBox(width: 8),
                                    Flexible(child: Text(m['text'])),
                                  ]))));
                })),
        if (progress != null) LinearProgressIndicator(value: progress),
        Padding(
            padding: const EdgeInsets.all(8),
            child: Row(children: [
              IconButton(onPressed: progress == null ? attach : null, icon: const Icon(Icons.attach_file)),
              Expanded(
                  child: TextField(
                      controller: input,
                      onSubmitted: (_) => send(),
                      decoration: const InputDecoration(hintText: 'Сообщение', border: OutlineInputBorder()))),
              IconButton(onPressed: send, icon: const Icon(Icons.send)),
            ])),
      ])),
    );
  }
}
