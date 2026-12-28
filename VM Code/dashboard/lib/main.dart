import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:web/web.dart' as web;

// ---- Theme -----------------------------------------------------------------
class C {
  static const bg = Color(0xFF0B1220);
  static const surface = Color(0xFF111A2C);
  static const surface2 = Color(0xFF16233A);
  static const line = Color(0xFF24324D);
  static const text = Color(0xFFE8EEF8);
  static const muted = Color(0xFF93A4BD);
  static const accent = Color(0xFFFB923C);
  static const accentSoft = Color(0xFFFDBA74);
  static const link = Color(0xFF7DD3FC);
  static const ok = Color(0xFF34D399);
  static const warn = Color(0xFFFBBF24);
  static const err = Color(0xFFF87171);
}

const List<Color> kPalette = [
  Color(0xFFFB923C),
  Color(0xFF7DD3FC),
  Color(0xFF34D399),
  Color(0xFFFBBF24),
  Color(0xFFC084FC),
  Color(0xFFF472B6),
  Color(0xFFA3E635),
];

// Dark map filter: invert the OSM tiles and swap red/blue.
const ColorFilter kDarkMapFilter = ColorFilter.matrix(<double>[
  0, 0, -0.9, 0, 229.5,
  0, -0.9, 0, 0, 229.5,
  -0.9, 0, 0, 0, 229.5,
  0, 0, 0, 1, 0,
]);

// ---- Model -----------------------------------------------------------------
class AlertItem {
  final int id;
  final String event;
  final double latitude;
  final double longitude;
  final String? timestamp;
  final String receivedAt;
  final String model;
  final String area;

  AlertItem({
    required this.id,
    required this.event,
    required this.latitude,
    required this.longitude,
    required this.timestamp,
    required this.receivedAt,
    required this.model,
    required this.area,
  });

  factory AlertItem.fromJson(Map<String, dynamic> j) => AlertItem(
        id: (j['id'] as num).toInt(),
        event: (j['event'] ?? 'unknown').toString(),
        latitude: (j['latitude'] as num).toDouble(),
        longitude: (j['longitude'] as num).toDouble(),
        timestamp: j['timestamp']?.toString(),
        receivedAt: (j['received_at'] ?? '').toString(),
        model: (j['model'] ?? '').toString(),
        area: (j['area'] ?? '').toString(),
      );

  /// Phone model when known, otherwise the event type.
  String get title => model.isNotEmpty ? model : event;

  DateTime get time {
    final raw = (timestamp != null && timestamp!.isNotEmpty)
        ? timestamp!
        : receivedAt;
    return DateTime.tryParse(raw)?.toLocal() ??
        DateTime.fromMillisecondsSinceEpoch(0);
  }
}

// ---- Time helpers ----------------------------------------------------------
String _two(int n) => n.toString().padLeft(2, '0');
const List<String> _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

String absoluteTime(DateTime d) {
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final ampm = d.hour < 12 ? 'AM' : 'PM';
  return '${d.month}/${d.day}/${d.year}, $h:${_two(d.minute)}:${_two(d.second)} $ampm';
}

String clockTime(DateTime d) {
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final ampm = d.hour < 12 ? 'AM' : 'PM';
  return '$h:${_two(d.minute)}:${_two(d.second)} $ampm';
}

String relativeTime(DateTime when, DateTime now) {
  var diff = now.difference(when).inMilliseconds;
  if (diff < 0) diff = 0;
  final min = diff ~/ 60000;
  if (min < 1) return 'just now';
  if (min < 60) return '$min min ago';
  final hours = min ~/ 60;
  if (hours < 24) return '$hours h ago';
  return '${hours ~/ 24} d ago';
}

String dayKey(DateTime d) => '${d.year}-${d.month}-${d.day}';

// ---- App -------------------------------------------------------------------
void main() {
  runApp(const PickGuardApp());
}

class PickGuardApp extends StatelessWidget {
  const PickGuardApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PickGuard Alerts',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: C.bg,
        fontFamily: 'Roboto',
        colorScheme: const ColorScheme.dark(
          primary: C.accent,
          surface: C.surface,
        ),
      ),
      home: const DashboardPage(),
    );
  }
}

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  List<AlertItem> _alerts = [];
  bool _loading = true;
  String? _error;
  String _connection = 'connecting';
  DateTime? _lastUpdated;
  DateTime _now = DateTime.now();

  web.EventSource? _source;
  Timer? _nowTimer;
  Timer? _pollTimer;

  final MapController _map = MapController();
  final GlobalKey _mapKey = GlobalKey();
  bool _fitted = false;
  int? _selectedId;

  @override
  void initState() {
    super.initState();
    _load();
    _connectLive();
    _nowTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _nowTimer?.cancel();
    _pollTimer?.cancel();
    _source?.close();
    super.dispose();
  }

  // ---- Data ----------------------------------------------------------------
  Future<void> _load() async {
    try {
      final res = await http.get(Uri.parse('/api/alerts?limit=500'));
      if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
      final raw = jsonDecode(res.body) as List<dynamic>;
      final items = raw
          .map((e) => AlertItem.fromJson(e as Map<String, dynamic>))
          .toList();
      if (!mounted) return;
      setState(() {
        _alerts = items;
        _loading = false;
        _error = null;
        _lastUpdated = DateTime.now();
        _now = DateTime.now();
        if (_selectedId != null &&
            !_alerts.any((a) => a.id == _selectedId)) {
          _selectedId = null;
        }
      });
      _fitOnce();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  void _startPolling() {
    _pollTimer ??= Timer.periodic(const Duration(seconds: 10), (_) => _load());
  }

  void _connectLive() {
    try {
      final source = web.EventSource('/api/events');
      _source = source;
      source.addEventListener(
        'open',
        ((web.Event _) {
          if (!mounted) return;
          setState(() => _connection = 'live');
          _load();
        }).toJS,
      );
      source.addEventListener(
        'message',
        ((web.Event _) {
          if (mounted) _load();
        }).toJS,
      );
      source.addEventListener(
        'error',
        ((web.Event _) {
          if (!mounted) return;
          // readyState 2 = CLOSED (the browser gave up reconnecting)
          if (source.readyState == 2) {
            setState(() => _connection = 'offline');
            _startPolling();
          } else {
            setState(() => _connection = 'reconnecting');
          }
        }).toJS,
      );
    } catch (_) {
      _connection = 'offline';
      _startPolling();
    }
  }

  // ---- Map helpers ---------------------------------------------------------
  void _fitOnce() {
    if (_fitted || _alerts.isEmpty) return;
    _fitted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _fitAll());
  }

  void _fitAll() {
    if (_alerts.isEmpty) return;
    final pts = _alerts.map((a) => LatLng(a.latitude, a.longitude)).toList();
    if (pts.length == 1) {
      _map.move(pts.first, 16);
      return;
    }
    _map.fitCamera(
      CameraFit.bounds(
        bounds: LatLngBounds.fromPoints(pts),
        padding: const EdgeInsets.all(40),
        maxZoom: 16,
      ),
    );
  }

  void _focusAlert(AlertItem a, bool wide) {
    setState(() => _selectedId = a.id);
    _map.move(LatLng(a.latitude, a.longitude), 16);
    if (!wide) {
      final ctx = _mapKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 300),
          alignment: 0.05,
        );
      }
    }
  }

  // ---- Status --------------------------------------------------------------
  String get _statusText {
    if (_error != null) return 'Cannot reach server';
    if (_connection == 'live') return 'Live';
    if (_connection == 'offline') return 'Offline';
    if (_connection == 'reconnecting') return 'Reconnecting…';
    return 'Connecting…';
  }

  Color get _statusColor {
    if (_error != null) return C.err;
    if (_connection == 'live') return C.ok;
    if (_connection == 'offline') return C.err;
    return C.warn;
  }

  // ---- Build ---------------------------------------------------------------
  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final wide = size.width > 960;
    return Scaffold(
      backgroundColor: C.bg,
      body: SingleChildScrollView(
        child: Column(
          children: [
            _topbar(wide),
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1500),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    wide ? 24 : 14,
                    wide ? 18 : 14,
                    wide ? 24 : 14,
                    28,
                  ),
                  child: wide
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(flex: 165, child: _mainColumn(true, size)),
                            const SizedBox(width: 18),
                            Expanded(flex: 100, child: _feedCard(true, size)),
                          ],
                        )
                      : Column(
                          children: [
                            _mainColumn(false, size),
                            const SizedBox(height: 14),
                            _feedCard(false, size),
                          ],
                        ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topbar(bool wide) {
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: wide ? 24 : 14, vertical: 14),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: C.line)),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1500),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              RichText(
                text: const TextSpan(
                  style: TextStyle(
                    fontSize: 16.8,
                    fontWeight: FontWeight.w600,
                    color: C.text,
                    letterSpacing: 0.15,
                  ),
                  children: [
                    TextSpan(text: 'PickGuard '),
                    TextSpan(text: 'Alerts', style: TextStyle(color: C.accent)),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_lastUpdated != null)
                    Text(
                      'Updated ${clockTime(_lastUpdated!)}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: C.muted,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  _pill(),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pill() {
    final color = _statusColor;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 7),
          Text(
            _statusText,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _mainColumn(bool wide, Size size) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _statsRow(),
        const SizedBox(height: 18),
        _mapCard(wide, size),
        const SizedBox(height: 18),
        if (wide)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 135, child: _dailyChartCard()),
              const SizedBox(width: 18),
              Expanded(flex: 100, child: _typesChartCard()),
            ],
          )
        else ...[
          _dailyChartCard(),
          const SizedBox(height: 14),
          _typesChartCard(),
        ],
      ],
    );
  }

  // ---- Stats ---------------------------------------------------------------
  Widget _statsRow() {
    final dayAgo = _now.subtract(const Duration(hours: 24));
    final last24 =
        _alerts.where((a) => !a.time.isBefore(dayAgo)).length;
    final last = _alerts.isEmpty ? null : _alerts.first;
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: _stat('Alerts shown', '${_alerts.length}')),
          const SizedBox(width: 10),
          Expanded(child: _stat('Last 24 hours', '$last24')),
          const SizedBox(width: 10),
          Expanded(
            child: _stat(
              'Last alert',
              last == null ? '—' : relativeTime(last.time, _now),
              sub: last == null
                  ? 'Waiting for the first alert'
                  : absoluteTime(last.time),
            ),
          ),
        ],
      ),
    );
  }

  Widget _stat(String label, String value, {String? sub}) {
    final small = value.length > 10;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: C.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 12.5, color: C.muted)),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: small ? 17.5 : 24.8,
              fontWeight: FontWeight.w600,
              height: 1.2,
              color: C.text,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (sub != null) ...[
            const SizedBox(height: 2),
            Text(
              sub,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.2, color: C.muted),
            ),
          ],
        ],
      ),
    );
  }

  // ---- Map -----------------------------------------------------------------
  Widget _mapCard(bool wide, Size size) {
    final height = wide ? 400.0 : math.max(300.0, size.height * 0.5);
    AlertItem? selected;
    for (final a in _alerts) {
      if (a.id == _selectedId) selected = a;
    }
    return Container(
      key: _mapKey,
      height: height,
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: C.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          FlutterMap(
            mapController: _map,
            options: MapOptions(
              initialCenter: const LatLng(20, 0),
              initialZoom: 2,
              backgroundColor: const Color(0xFF0D1526),
              onTap: (_, _) => setState(() => _selectedId = null),
            ),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'com.pickguard.dashboard',
                tileBuilder: (context, child, tile) => ColorFiltered(
                  colorFilter: kDarkMapFilter,
                  child: child,
                ),
              ),
              MarkerLayer(
                markers: [
                  for (int i = 0; i < _alerts.length; i++)
                    _markerFor(_alerts[i], i == 0),
                ],
              ),
            ],
          ),
          Positioned(
            top: 12,
            right: 12,
            child: _fitButton(),
          ),
          if (selected != null)
            Positioned(
              left: 12,
              bottom: 12,
              child: _mapInfo(selected),
            ),
        ],
      ),
    );
  }

  Marker _markerFor(AlertItem a, bool latest) {
    final size = latest ? 22.0 : 15.0;
    return Marker(
      point: LatLng(a.latitude, a.longitude),
      width: size,
      height: size,
      child: GestureDetector(
        onTap: () => setState(() => _selectedId = a.id),
        child: Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: latest ? C.accent : const Color(0xFFC2410C),
            border: Border.all(
              color: latest ? const Color(0xFFFFF7ED) : const Color(0xFFFED7AA),
              width: 2,
            ),
            boxShadow: const [
              BoxShadow(color: Color(0x55000000), blurRadius: 5),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fitButton() {
    final enabled = _alerts.isNotEmpty;
    return Material(
      color: C.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: C.line),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: enabled ? _fitAll : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Text(
            'Fit all',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: enabled ? C.text : C.muted,
            ),
          ),
        ),
      ),
    );
  }

  Widget _mapInfo(AlertItem a) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 280),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: C.line),
        boxShadow: const [
          BoxShadow(color: Color(0x73000000), blurRadius: 16, offset: Offset(0, 4)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  a.title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    color: C.accentSoft,
                    fontSize: 13.5,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              InkWell(
                onTap: () => setState(() => _selectedId = null),
                child: const Padding(
                  padding: EdgeInsets.all(2),
                  child: Icon(Icons.close, size: 15, color: C.muted),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            absoluteTime(a.time),
            style: const TextStyle(fontSize: 12, color: C.muted),
          ),
          if (a.area.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              a.area,
              style: const TextStyle(fontSize: 12, color: C.muted),
            ),
          ],
          const SizedBox(height: 2),
          Text(
            '${a.latitude.toStringAsFixed(6)}, ${a.longitude.toStringAsFixed(6)}',
            style: const TextStyle(fontSize: 12, color: C.text),
          ),
        ],
      ),
    );
  }

  // ---- Charts --------------------------------------------------------------
  ({List<String> labels, List<int> values}) _buildDaily() {
    final start = DateTime(_now.year, _now.month, _now.day);
    final keys = <String>[];
    final labels = <String>[];
    final counts = <String, int>{};
    for (int i = 6; i >= 0; i--) {
      final d = DateTime(start.year, start.month, start.day - i);
      final k = dayKey(d);
      keys.add(k);
      labels.add('${_weekdays[d.weekday - 1]} ${d.day}');
      counts[k] = 0;
    }
    for (final a in _alerts) {
      final k = dayKey(a.time);
      if (counts.containsKey(k)) counts[k] = counts[k]! + 1;
    }
    return (labels: labels, values: keys.map((k) => counts[k]!).toList());
  }

  List<({String name, int value})> _buildTypes() {
    final counts = <String, int>{};
    for (final a in _alerts) {
      counts[a.event] = (counts[a.event] ?? 0) + 1;
    }
    final list = counts.entries
        .map((e) => (name: e.key, value: e.value))
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return list;
  }

  Widget _chartCard(String title, String hint, Widget child) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: C.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 14.7,
              fontWeight: FontWeight.w600,
              color: C.text,
            ),
          ),
          const SizedBox(height: 2),
          Text(hint, style: const TextStyle(fontSize: 12.2, color: C.muted)),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }

  Widget _dailyChartCard() {
    final daily = _buildDaily();
    final values = daily.values;
    final labels = daily.labels;
    final hasDaily = values.any((v) => v > 0);
    final maxVal = values.fold<int>(0, math.max);
    final interval = maxVal <= 5 ? 1.0 : (maxVal / 4).ceilToDouble();
    final maxY = math.max(interval * 2, (maxVal / interval).ceil() * interval);

    return _chartCard(
      'Alerts per day',
      'Last 7 days, local time',
      SizedBox(
        height: 200,
        child: Stack(
          alignment: Alignment.center,
          children: [
            BarChart(
              BarChartData(
                alignment: BarChartAlignment.spaceAround,
                minY: 0,
                maxY: maxY,
                gridData: FlGridData(
                  show: true,
                  drawVerticalLine: false,
                  horizontalInterval: interval,
                  getDrawingHorizontalLine: (value) =>
                      const FlLine(color: Color(0xFF1C2942), strokeWidth: 1),
                ),
                borderData: FlBorderData(show: false),
                titlesData: FlTitlesData(
                  topTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  rightTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  leftTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: 28,
                      interval: interval,
                      getTitlesWidget: (value, meta) => Text(
                        value.toInt().toString(),
                        style: const TextStyle(fontSize: 11, color: C.muted),
                      ),
                    ),
                  ),
                  bottomTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: 26,
                      getTitlesWidget: (value, meta) {
                        final i = value.toInt();
                        if (i < 0 || i >= labels.length) {
                          return const SizedBox.shrink();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            labels[i],
                            style:
                                const TextStyle(fontSize: 11, color: C.muted),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                barTouchData: BarTouchData(
                  touchTooltipData: BarTouchTooltipData(
                    getTooltipColor: (group) => const Color(0xFF0F172A),
                    getTooltipItem: (group, groupIndex, rod, rodIndex) =>
                        BarTooltipItem(
                      '${labels[group.x]}: ${rod.toY.toInt()}',
                      const TextStyle(color: C.text, fontSize: 12),
                    ),
                  ),
                ),
                barGroups: [
                  for (int i = 0; i < values.length; i++)
                    BarChartGroupData(
                      x: i,
                      barRods: [
                        BarChartRodData(
                          toY: values[i].toDouble(),
                          color: C.accent,
                          width: 18,
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(4),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
            if (!hasDaily)
              const Text(
                'No alerts in the last 7 days',
                style: TextStyle(fontSize: 12, color: C.muted),
              ),
          ],
        ),
      ),
    );
  }

  Widget _typesChartCard() {
    final types = _buildTypes();
    final total = types.fold<int>(0, (sum, t) => sum + t.value);

    return _chartCard(
      'Event types',
      'Share of the alerts shown',
      Column(
        children: [
          SizedBox(
            height: 170,
            child: types.isEmpty
                ? const Center(
                    child: Text(
                      'No alerts yet',
                      style: TextStyle(fontSize: 12, color: C.muted),
                    ),
                  )
                : PieChart(
                    PieChartData(
                      sectionsSpace: 2,
                      centerSpaceRadius: 38,
                      startDegreeOffset: -90,
                      sections: [
                        for (int i = 0; i < types.length; i++)
                          PieChartSectionData(
                            value: types[i].value.toDouble(),
                            color: kPalette[i % kPalette.length],
                            radius: 28,
                            showTitle: false,
                          ),
                      ],
                    ),
                  ),
          ),
          if (types.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              alignment: WrapAlignment.center,
              children: [
                for (int i = 0; i < types.length; i++)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: kPalette[i % kPalette.length],
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '${types[i].name} '
                        '(${(types[i].value * 100 / total).round()}%)',
                        style: const TextStyle(fontSize: 11.5, color: C.muted),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 4),
          ],
        ],
      ),
    );
  }

  // ---- Feed ----------------------------------------------------------------
  Widget _feedCard(bool wide, Size size) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 8),
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: C.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Recent alerts',
                  style: TextStyle(
                    fontSize: 15.2,
                    fontWeight: FontWeight.w600,
                    color: C.text,
                  ),
                ),
                Text(
                  '${_alerts.length}',
                  style: const TextStyle(fontSize: 12.5, color: C.muted),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (_loading)
            _feedNote('Loading alerts…')
          else if (_alerts.isEmpty && _error != null)
            _feedNote('Cannot load alerts: $_error')
          else if (_alerts.isEmpty)
            _feedNote(
              'No alerts yet. New alerts from the ESP32 appear here at once.',
            )
          else
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: wide ? math.max(240.0, size.height - 150) : 460,
              ),
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.only(bottom: 4),
                itemCount: _alerts.length,
                itemBuilder: (context, i) => _alertTile(_alerts[i], i == 0, wide),
              ),
            ),
        ],
      ),
    );
  }

  Widget _feedNote(String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13.5, color: C.muted),
      ),
    );
  }

  Widget _alertTile(AlertItem a, bool latest, bool wide) {
    final coords =
        '${a.latitude.toStringAsFixed(6)}, ${a.longitude.toStringAsFixed(6)}';
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: C.surface2,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: latest ? const Color(0x80FB923C) : C.line,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Expanded(
                child: Text(
                  a.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    color: C.accentSoft,
                    fontSize: 15,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Text(
                relativeTime(a.time, _now),
                style: const TextStyle(fontSize: 12, color: C.muted),
              ),
            ],
          ),
          if (a.area.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                const Icon(Icons.location_city_outlined,
                    size: 14, color: C.muted),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    a.area,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: C.muted),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: () => _focusAlert(a, wide),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.place_outlined, size: 15, color: C.accent),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          coords,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            color: C.text,
                            fontFamily: 'monospace',
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              InkWell(
                onTap: () => web.window.open(
                  'https://www.google.com/maps?q=${a.latitude},${a.longitude}',
                  '_blank',
                ),
                child: const Text(
                  'Google Maps',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: C.link,
                    decoration: TextDecoration.underline,
                    decorationColor: C.link,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
