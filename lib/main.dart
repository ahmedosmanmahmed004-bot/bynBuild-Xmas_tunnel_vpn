import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

const kBg = Color(0xFF040B07);
const kCard = Color(0xFF0C1A12);
const kCard2 = Color(0xFF12281B);
const kGreen = Color(0xFF00E676);
const kGreenDeep = Color(0xFF00A152);
const kGold = Color(0xFFE6C76A);
const kMuted = Color(0xFF86A596);

const kDefaultPayload =
    'GET / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf][crlf]';
const kModes = ['SSH مباشر', 'SSH + Payload', 'SSH + SSL/SNI'];

String modeName(int m) => kModes[m < 0 || m > 2 ? 0 : m];

String newId() => DateTime.now().microsecondsSinceEpoch.toString();

// ───────────────────────── النموذج ─────────────────────────
class Srv {
  String id, name, host, user, pass, payload, proxyHost, sni;
  int port, proxyPort, mode;

  Srv({
    required this.id,
    this.name = '',
    this.host = '',
    this.port = 22,
    this.user = '',
    this.pass = '',
    this.mode = 0,
    this.payload = kDefaultPayload,
    this.proxyHost = '',
    this.proxyPort = 0,
    this.sni = '',
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'user': user,
        'pass': pass,
        'mode': mode,
        'payload': payload,
        'proxyHost': proxyHost,
        'proxyPort': proxyPort,
        'sni': sni,
      };

  factory Srv.fromJson(Map<String, dynamic> j) => Srv(
        id: (j['id'] ?? newId()).toString(),
        name: (j['name'] ?? '').toString(),
        host: (j['host'] ?? '').toString(),
        port: int.tryParse('${j['port']}') ?? 22,
        user: (j['user'] ?? '').toString(),
        pass: (j['pass'] ?? '').toString(),
        mode: int.tryParse('${j['mode']}') ?? 0,
        payload: (j['payload'] ?? kDefaultPayload).toString(),
        proxyHost: (j['proxyHost'] ?? '').toString(),
        proxyPort: int.tryParse('${j['proxyPort']}') ?? 0,
        sni: (j['sni'] ?? '').toString(),
      );

  String export() {
    final m = toJson()..remove('id');
    return 'xmas://${base64Url.encode(utf8.encode(jsonEncode(m)))}';
  }

  static Srv? parse(String raw) {
    final t = raw.trim();
    try {
      if (t.startsWith('xmas://')) {
        final j = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(t.substring(7)))));
        final s = Srv.fromJson(Map<String, dynamic>.from(j as Map));
        s.id = newId();
        return s.host.isEmpty ? null : s;
      }
      final r = RegExp(r'^([^:@\s]+):(\d{1,5})[@:]([^:\s]+):(.+)$').firstMatch(t);
      if (r != null) {
        return Srv(
          id: newId(),
          name: r.group(1)!,
          host: r.group(1)!,
          port: int.parse(r.group(2)!),
          user: r.group(3)!,
          pass: r.group(4)!,
        );
      }
    } catch (_) {}
    return null;
  }
}

// ───────────────────────── المتحكم ─────────────────────────
class Vpn extends ChangeNotifier {
  static const _m = MethodChannel('xmas/vpn');
  static const _e = EventChannel('xmas/events');

  List<Srv> servers = [];
  String? selId;
  String state = 'idle'; // idle | connecting | connected | error
  String error = '';
  DateTime? since;
  Duration elapsed = Duration.zero;
  final List<String> logs = [];
  Timer? _t;
  SharedPreferences? _p;

  Srv? get selected {
    for (final s in servers) {
      if (s.id == selId) return s;
    }
    return null;
  }

  Future<void> init() async {
    _p = await SharedPreferences.getInstance();
    try {
      final l = jsonDecode(_p!.getString('servers') ?? '[]') as List;
      servers = l.map((e) => Srv.fromJson(Map<String, dynamic>.from(e as Map))).toList();
    } catch (_) {}
    selId = _p!.getString('sel');
    if (selected == null && servers.isNotEmpty) selId = servers.first.id;
    _e.receiveBroadcastStream().listen(_onEvent, onError: (_) {});
    try {
      if (await _m.invokeMethod<bool>('isRunning') == true) _set('connected');
    } catch (_) {}
    notifyListeners();
  }

  void addLog(String m) {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    logs.add('${two(n.hour)}:${two(n.minute)}:${two(n.second)}  $m');
    if (logs.length > 300) logs.removeAt(0);
    notifyListeners();
  }

  void _onEvent(dynamic ev) {
    final m = Map<String, dynamic>.from(ev as Map);
    final st = (m['state'] ?? '') as String;
    final msg = (m['msg'] ?? '') as String;
    if (msg.isNotEmpty) addLog(msg);
    if (st == 'log') return;
    if (st == 'error') error = msg;
    _set(st == 'disconnected' ? 'idle' : st);
  }

  void _set(String s) {
    state = s;
    _t?.cancel();
    if (s == 'connected') {
      since ??= DateTime.now();
      _t = Timer.periodic(const Duration(seconds: 1), (_) {
        elapsed = DateTime.now().difference(since!);
        notifyListeners();
      });
    } else {
      since = null;
      elapsed = Duration.zero;
    }
    notifyListeners();
  }

  Future<void> _save() async {
    await _p?.setString('servers', jsonEncode(servers.map((e) => e.toJson()).toList()));
    if (selId != null) await _p?.setString('sel', selId!);
  }

  void select(String id) {
    selId = id;
    _save();
    notifyListeners();
  }

  void upsert(Srv s) {
    final i = servers.indexWhere((e) => e.id == s.id);
    if (i >= 0) {
      servers[i] = s;
    } else {
      servers.add(s);
    }
    selId ??= s.id;
    _save();
    notifyListeners();
  }

  void remove(String id) {
    servers.removeWhere((e) => e.id == id);
    if (selId == id) selId = servers.isEmpty ? null : servers.first.id;
    _save();
    notifyListeners();
  }

  Future<String?> toggle() async {
    if (state == 'connecting' || state == 'connected') {
      try {
        await _m.invokeMethod('disconnect');
      } catch (_) {}
      _set('idle');
      return null;
    }
    final s = selected;
    if (s == null) return 'أضف سيرفر أولاً من تبويب السيرفرات';
    error = '';
    _set('connecting');
    addLog('الاتصال بالسيرفر: ${s.name.isEmpty ? s.host : s.name}');
    try {
      await _m.invokeMethod('connect', jsonEncode(s.toJson()));
    } on PlatformException catch (e) {
      error = e.message ?? 'خطأ غير معروف';
      _set('error');
    }
    return null;
  }
}

final vpn = Vpn();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: kBg,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  await vpn.init();
  runApp(const XmasApp());
}

class XmasApp extends StatelessWidget {
  const XmasApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Xmas VPN',
      debugShowCheckedModeBanner: false,
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: kBg,
        colorScheme: const ColorScheme.dark(
          primary: kGreen,
          secondary: kGold,
          surface: kCard,
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: kCard2,
          labelStyle: const TextStyle(color: kMuted),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide.none,
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: const BorderSide(color: kGreen, width: 1.2),
          ),
        ),
      ),
      home: const Shell(),
    );
  }
}

void toast(BuildContext c, String m) {
  ScaffoldMessenger.of(c)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(m),
      behavior: SnackBarBehavior.floating,
      backgroundColor: kCard2,
    ));
}

// ───────────────────────── الهيكل ─────────────────────────
class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  int tab = 0;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: vpn,
      builder: (context, _) => Scaffold(
        body: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF0A2216), kBg],
              stops: [0, .55],
            ),
          ),
          child: SafeArea(
            child: IndexedStack(
              index: tab,
              children: [
                HomePage(onPickServer: () => setState(() => tab = 1)),
                ServersPage(),
                LogsPage(),
              ],
            ),
          ),
        ),
        bottomNavigationBar: NavigationBar(
          backgroundColor: kCard,
          indicatorColor: kGreen.withOpacity(.18),
          selectedIndex: tab,
          onDestinationSelected: (i) => setState(() => tab = i),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.power_settings_new), label: 'الاتصال'),
            NavigationDestination(icon: Icon(Icons.dns_rounded), label: 'السيرفرات'),
            NavigationDestination(icon: Icon(Icons.receipt_long_rounded), label: 'السجل'),
          ],
        ),
      ),
    );
  }
}

// ───────────────────────── الرئيسية ─────────────────────────
class HomePage extends StatelessWidget {
  final VoidCallback onPickServer;
  const HomePage({super.key, required this.onPickServer});

  String _fmt(Duration d) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final st = vpn.state;
    final s = vpn.selected;
    final label = switch (st) {
      'connected' => 'متصل',
      'connecting' => 'جاري الاتصال...',
      'error' => 'فشل الاتصال',
      _ => 'غير متصل',
    };
    final color = switch (st) {
      'connected' => kGreen,
      'connecting' => kGold,
      'error' => const Color(0xFFFF5252),
      _ => kMuted,
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  gradient: const LinearGradient(colors: [kGreen, kGreenDeep]),
                ),
                child: const Icon(Icons.ac_unit_rounded, color: kBg, size: 24),
              ),
              const SizedBox(width: 12),
              const Text('Xmas VPN',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, letterSpacing: .5)),
              const Spacer(),
              const Icon(Icons.verified_user_rounded, color: kGold, size: 22),
            ],
          ),
          const Spacer(),
          PowerButton(state: st, onTap: () async {
            final err = await vpn.toggle();
            if (err != null && context.mounted) toast(context, err);
          }),
          const SizedBox(height: 28),
          Text(label,
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: color)),
          const SizedBox(height: 6),
          if (st == 'connected')
            Text(_fmt(vpn.elapsed),
                style: const TextStyle(
                    fontSize: 20, color: kGold, fontWeight: FontWeight.w600,
                    fontFeatures: [FontFeature.tabularFigures()]))
          else if (st == 'error' && vpn.error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(vpn.error,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 13)),
            )
          else
            const Text('اضغط على الزر للاتصال', style: TextStyle(color: kMuted)),
          const Spacer(),
          InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: (st == 'connected' || st == 'connecting') ? null : onPickServer,
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: kCard,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: kGreen.withOpacity(.25)),
              ),
              child: Row(
                children: [
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      color: kGreen.withOpacity(.12),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Icon(Icons.lock_rounded, color: kGreen),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: s == null
                        ? const Text('لا يوجد سيرفر — اضغط للإضافة',
                            style: TextStyle(color: kMuted))
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(s.name.isEmpty ? s.host : s.name,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w700, fontSize: 16)),
                              const SizedBox(height: 3),
                              Text('${s.host}:${s.port}  •  ${modeName(s.mode)}',
                                  textDirection: TextDirection.ltr,
                                  style: const TextStyle(color: kMuted, fontSize: 12)),
                            ],
                          ),
                  ),
                  const Icon(Icons.chevron_left_rounded, color: kMuted),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class PowerButton extends StatefulWidget {
  final String state;
  final VoidCallback onTap;
  const PowerButton({super.key, required this.state, required this.onTap});
  @override
  State<PowerButton> createState() => _PowerButtonState();
}

class _PowerButtonState extends State<PowerButton> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(seconds: 3))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final on = widget.state == 'connected';
    final busy = widget.state == 'connecting';
    final c = on ? kGreen : (busy ? kGold : const Color(0xFF2C4A3A));
    return GestureDetector(
      onTap: widget.onTap,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final p = (on || busy) ? _c.value : 0.0;
          return SizedBox(
            width: 250,
            height: 250,
            child: Stack(
              alignment: Alignment.center,
              children: [
                for (final k in [0.0, 0.5])
                  if (on || busy)
                    Opacity(
                      opacity: (1 - ((p + k) % 1)).clamp(0.0, 1.0) * .35,
                      child: Container(
                        width: 170 + 80 * ((p + k) % 1),
                        height: 170 + 80 * ((p + k) % 1),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: c, width: 2),
                        ),
                      ),
                    ),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 400),
                  width: 170,
                  height: 170,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [c.withOpacity(on ? .55 : .25), kCard],
                      radius: .95,
                    ),
                    border: Border.all(color: c, width: 3),
                    boxShadow: [
                      BoxShadow(
                          color: c.withOpacity(on ? .55 : .15),
                          blurRadius: on ? 50 : 20,
                          spreadRadius: on ? 6 : 0),
                    ],
                  ),
                  child: busy
                      ? Padding(
                          padding: const EdgeInsets.all(58),
                          child: CircularProgressIndicator(color: kGold, strokeWidth: 4,
                              value: null, backgroundColor: kGold.withOpacity(.15)),
                        )
                      : Transform.rotate(
                          angle: on ? math.sin(_c.value * 2 * math.pi) * .04 : 0,
                          child: Icon(Icons.power_settings_new_rounded,
                              size: 78, color: on ? Colors.white : kMuted),
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ───────────────────────── السيرفرات ─────────────────────────
class ServersPage extends StatelessWidget {
  const ServersPage({super.key});

  Future<void> _edit(BuildContext context, [Srv? s]) async {
    final r = await Navigator.push<Srv>(
        context, MaterialPageRoute(builder: (_) => EditPage(srv: s)));
    if (r != null) vpn.upsert(r);
  }

  Future<void> _import(BuildContext context) async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final s = Srv.parse(d?.text ?? '');
    if (!context.mounted) return;
    if (s == null) {
      toast(context, 'الحافظة لا تحتوي على سيرفر صالح (xmas://… أو host:port@user:pass)');
      return;
    }
    vpn.upsert(s);
    toast(context, 'تم استيراد: ${s.name}');
  }

  @override
  Widget build(BuildContext context) {
    final busy = vpn.state == 'connected' || vpn.state == 'connecting';
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('السيرفرات', style: TextStyle(fontWeight: FontWeight.w800)),
        actions: [
          IconButton(
            tooltip: 'استيراد من الحافظة',
            icon: const Icon(Icons.content_paste_rounded, color: kGold),
            onPressed: () => _import(context),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: kGreen,
        foregroundColor: kBg,
        icon: const Icon(Icons.add_rounded),
        label: const Text('إضافة سيرفر', style: TextStyle(fontWeight: FontWeight.w800)),
        onPressed: () => _edit(context),
      ),
      body: vpn.servers.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  'لا توجد سيرفرات بعد.\nأضف حساب SSH بنفسك أو استورد كونفج من الحافظة.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: kMuted, height: 1.7),
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 100),
              itemCount: vpn.servers.length,
              itemBuilder: (context, i) {
                final s = vpn.servers[i];
                final sel = s.id == vpn.selId;
                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: kCard,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                        color: sel ? kGreen : kGreen.withOpacity(.1), width: sel ? 1.6 : 1),
                  ),
                  child: ListTile(
                    contentPadding: const EdgeInsets.fromLTRB(8, 6, 16, 6),
                    onTap: busy
                        ? () => toast(context, 'اقطع الاتصال أولاً لتغيير السيرفر')
                        : () => vpn.select(s.id),
                    leading: Icon(sel ? Icons.radio_button_checked : Icons.radio_button_off,
                        color: sel ? kGreen : kMuted),
                    title: Text(s.name.isEmpty ? s.host : s.name,
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    subtitle: Text('${s.host}:${s.port}  •  ${modeName(s.mode)}',
                        textDirection: TextDirection.ltr,
                        textAlign: TextAlign.right,
                        style: const TextStyle(color: kMuted, fontSize: 12)),
                    trailing: PopupMenuButton<String>(
                      color: kCard2,
                      onSelected: (v) async {
                        if (v == 'edit') {
                          _edit(context, s);
                        } else if (v == 'copy') {
                          await Clipboard.setData(ClipboardData(text: s.export()));
                          if (context.mounted) toast(context, 'تم نسخ الكونفج');
                        } else if (v == 'del') {
                          vpn.remove(s.id);
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'edit', child: Text('تعديل')),
                        PopupMenuItem(value: 'copy', child: Text('نسخ الكونفج')),
                        PopupMenuItem(value: 'del', child: Text('حذف')),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}

class EditPage extends StatefulWidget {
  final Srv? srv;
  const EditPage({super.key, this.srv});
  @override
  State<EditPage> createState() => _EditPageState();
}

class _EditPageState extends State<EditPage> {
  late final Srv s = widget.srv == null
      ? Srv(id: newId())
      : Srv.fromJson(widget.srv!.toJson());
  late final name = TextEditingController(text: s.name);
  late final host = TextEditingController(text: s.host);
  late final port = TextEditingController(text: '${s.port}');
  late final user = TextEditingController(text: s.user);
  late final pass = TextEditingController(text: s.pass);
  late final payload = TextEditingController(text: s.payload);
  late final proxyHost = TextEditingController(text: s.proxyHost);
  late final proxyPort = TextEditingController(text: s.proxyPort == 0 ? '' : '${s.proxyPort}');
  late final sni = TextEditingController(text: s.sni);
  bool hide = true;

  Widget field(TextEditingController c, String l,
      {bool ltr = true, TextInputType? kb, int lines = 1, Widget? suffix, bool obscure = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: c,
        keyboardType: kb,
        maxLines: lines,
        obscureText: obscure,
        textDirection: ltr ? TextDirection.ltr : TextDirection.rtl,
        decoration: InputDecoration(labelText: l, suffixIcon: suffix),
      ),
    );
  }

  void save() {
    final p = int.tryParse(port.text.trim()) ?? 0;
    if (host.text.trim().isEmpty || user.text.trim().isEmpty || pass.text.isEmpty) {
      toast(context, 'أدخل الهوست واسم المستخدم وكلمة المرور');
      return;
    }
    if (p < 1 || p > 65535) {
      toast(context, 'المنفذ غير صحيح');
      return;
    }
    if (s.mode == 2 && sni.text.trim().isEmpty && proxyHost.text.trim().isEmpty) {
      // SNI اختياري: إن تُرك فارغاً يُستخدم الهوست نفسه
    }
    s
      ..name = name.text.trim().isEmpty ? host.text.trim() : name.text.trim()
      ..host = host.text.trim()
      ..port = p
      ..user = user.text.trim()
      ..pass = pass.text
      ..payload = payload.text.trim().isEmpty ? kDefaultPayload : payload.text.trim()
      ..proxyHost = proxyHost.text.trim()
      ..proxyPort = int.tryParse(proxyPort.text.trim()) ?? 0
      ..sni = sni.text.trim();
    Navigator.pop(context, s);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        title: Text(widget.srv == null ? 'سيرفر جديد' : 'تعديل السيرفر',
            style: const TextStyle(fontWeight: FontWeight.w800)),
        actions: [
          TextButton(
            onPressed: save,
            child: const Text('حفظ',
                style: TextStyle(color: kGreen, fontWeight: FontWeight.w800, fontSize: 16)),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(18),
        children: [
          field(name, 'اسم السيرفر', ltr: false),
          Row(children: [
            Expanded(flex: 3, child: field(host, 'الهوست / IP', kb: TextInputType.url)),
            const SizedBox(width: 10),
            Expanded(child: field(port, 'المنفذ', kb: TextInputType.number)),
          ]),
          field(user, 'اسم المستخدم'),
          field(pass, 'كلمة المرور',
              obscure: hide,
              suffix: IconButton(
                icon: Icon(hide ? Icons.visibility_off : Icons.visibility, color: kMuted),
                onPressed: () => setState(() => hide = !hide),
              )),
          const SizedBox(height: 4),
          const Text('طريقة الاتصال', style: TextStyle(color: kGold, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (var i = 0; i < 3; i++)
                ChoiceChip(
                  label: Text(kModes[i]),
                  selected: s.mode == i,
                  selectedColor: kGreen.withOpacity(.25),
                  onSelected: (_) => setState(() => s.mode = i),
                ),
            ],
          ),
          const SizedBox(height: 14),
          if (s.mode == 1) ...[
            field(payload, 'Payload', lines: 4),
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  'المتغيرات: [host] [port] [host_port] [crlf] [cr] [lf]',
                  textDirection: TextDirection.ltr,
                  style: TextStyle(color: kMuted.withOpacity(.9), fontSize: 12),
                ),
              ),
            ),
            Wrap(spacing: 8, children: [
              ActionChip(
                label: const Text('قالب WebSocket'),
                onPressed: () => setState(() => payload.text = kDefaultPayload),
              ),
              ActionChip(
                label: const Text('قالب CONNECT'),
                onPressed: () => setState(() => payload.text =
                    'CONNECT [host_port] HTTP/1.1[crlf]Host: [host][crlf][crlf]'),
              ),
            ]),
            const SizedBox(height: 12),
          ],
          if (s.mode == 2) field(sni, 'SNI (اتركه فارغاً لاستخدام الهوست)'),
          if (s.mode != 0) ...[
            Row(children: [
              Expanded(flex: 3, child: field(proxyHost, 'بروكسي / هوست وسيط (اختياري)')),
              const SizedBox(width: 10),
              Expanded(child: field(proxyPort, 'المنفذ', kb: TextInputType.number)),
            ]),
          ],
          const SizedBox(height: 8),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: kGreen,
              foregroundColor: kBg,
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            onPressed: save,
            icon: const Icon(Icons.check_rounded),
            label: const Text('حفظ السيرفر',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────── السجل ─────────────────────────
class LogsPage extends StatelessWidget {
  const LogsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('السجل', style: TextStyle(fontWeight: FontWeight.w800)),
        actions: [
          IconButton(
            icon: const Icon(Icons.copy_rounded, color: kGold),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: vpn.logs.join('\n')));
              if (context.mounted) toast(context, 'تم نسخ السجل');
            },
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded, color: kMuted),
            onPressed: () {
              vpn.logs.clear();
              vpn.notifyListeners();
            },
          ),
        ],
      ),
      body: vpn.logs.isEmpty
          ? const Center(child: Text('السجل فارغ', style: TextStyle(color: kMuted)))
          : ListView.builder(
              padding: const EdgeInsets.all(16),
              reverse: true,
              itemCount: vpn.logs.length,
              itemBuilder: (_, i) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  vpn.logs[vpn.logs.length - 1 - i],
                  textDirection: TextDirection.ltr,
                  style: const TextStyle(color: kMuted, fontSize: 12.5, height: 1.4),
                ),
              ),
            ),
    );
  }
}
