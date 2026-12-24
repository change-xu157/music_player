import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 初始化后台播放：通知栏 / 锁屏 / 耳机按键控制
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.example.music_player.audio',
    androidNotificationChannelName: '音乐播放',
    androidNotificationOngoing: true,
  );
  runApp(const MusicApp());
}

/// 播放模式
enum PlayMode { loopAll, loopOne, shuffle }

class MusicApp extends StatelessWidget {
  const MusicApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '本地音乐',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          brightness: Brightness.dark,
          seedColor: Colors.deepPurple,
        ),
        scaffoldBackgroundColor: const Color(0xFF121212),
      ),
      home: const MusicHome(),
    );
  }
}

String _titleOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

String _formatDuration(Duration d) {
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return '$m:$s';
}

/// 一首歌：uri 为 SAF 返回的 content:// URI，name 为文件名
class Song {
  final String uri;
  final String name;
  const Song({required this.uri, required this.name});
}

class MusicHome extends StatefulWidget {
  const MusicHome({super.key});

  @override
  State<MusicHome> createState() => _MusicHomeState();
}

class _MusicHomeState extends State<MusicHome> {
  final AudioPlayer _player = AudioPlayer();
  List<AudioSource>? _sources;
  bool _playlistLoaded = false;

  /// 当前播放的歌曲下标（null 表示没有在播放，迷你播放器隐藏）
  final ValueNotifier<int?> _currentIndex = ValueNotifier<int?>(null);
  /// 是否正在缓冲/加载
  final ValueNotifier<bool> _loading = ValueNotifier<bool>(false);
  /// 最近一次加载/播放错误（显示在迷你播放器上，方便排查）
  final ValueNotifier<String?> _loadError = ValueNotifier<String?>(null);

  List<Song> _songs = [];
  bool _scanning = false;
  String? _scanError;
  String _query = '';
  String? _savedUri;
  PlayMode _mode = PlayMode.loopAll;

  final TextEditingController _searchCtrl = TextEditingController();

  StreamSubscription<PlayerException>? _errSub;
  StreamSubscription<ProcessingState>? _stateSub;
  StreamSubscription<int?>? _indexSub;

  static const _safChannel = MethodChannel('com.example.music_player/saf');
  static const _kTreeUri = 'last_tree_uri';
  static const _kPlayMode = 'play_mode';

  /// 调用原生 SAF 通道。冷启动时插件可能尚未注册完成，遇到
  /// MissingPluginException 就重试几次，避免偶发失败直接卡死核心功能。
  Future<T?> _safInvoke<T>(String method, [Map<dynamic, dynamic>? args]) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        return await _safChannel.invokeMethod<T>(method, args);
      } on MissingPluginException {
        if (attempt == 3) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
      }
    }
    return null;
  }

  @override
  void initState() {
    super.initState();

    _errSub = _player.errorStream.listen((e) {
      _loadError.value = '[${e.code}] ${e.message}';
      _loading.value = false;
    });

    _stateSub = _player.processingStateStream.listen((s) {
      _loading.value =
          s == ProcessingState.loading || s == ProcessingState.buffering;
    });

    // 自动连播 / 随机播放时，播放器的下标会自己变，界面跟着同步
    _indexSub = _player.currentIndexStream.listen((i) {
      if (i != null && i != _currentIndex.value && i < _songs.length) {
        _currentIndex.value = i;
      }
    });

    unawaited(_restore());
  }

  /// 启动时恢复：读取上次保存的目录与播放模式，并申请通知权限
  Future<void> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    final uri = prefs.getString(_kTreeUri);
    final modeIdx = prefs.getInt(_kPlayMode) ?? 0;
    if (!mounted) return;
    setState(() {
      _savedUri = uri;
      _mode = PlayMode.values[
          modeIdx.clamp(0, PlayMode.values.length - 1).toInt()];
    });

    unawaited(_requestNotificationPermission());

    if (uri != null && uri.isNotEmpty) {
      await _rescan(uri, silent: true);
    }
  }

  Future<void> _requestNotificationPermission() async {
    try {
      final ok = await _safInvoke<bool>('ensureNotificationPermission');
      if (ok != true && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('未授予通知权限，通知栏播放控制不可用，可在系统设置中开启')),
        );
      }
    } catch (e) {
      debugPrint('通知权限申请失败：$e');
    }
  }

  Future<void> _saveTreeUri(String uri) async {
    _savedUri = uri;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kTreeUri, uri);
  }

  Future<void> _clearTreeUri() async {
    _savedUri = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kTreeUri);
  }

  Future<void> _saveMode() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kPlayMode, _mode.index);
  }

  List<Song> _parseSongs(Object? raw) {
    return (raw as List<dynamic>? ?? [])
        .whereType<Map<dynamic, dynamic>>()
        .map((m) {
          final uri = (m['uri'] ?? '').toString();
          final name = (m['name'] ?? '').toString();
          return Song(uri: uri, name: name.isEmpty ? uri : name);
        })
        .where((s) => s.uri.isNotEmpty)
        .toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  /// 用系统目录选择器选文件夹并扫描
  Future<void> _pickAndScan() async {
    setState(() {
      _scanning = true;
      _scanError = null;
    });
    try {
      final res = await _safInvoke<Map<dynamic, dynamic>>('pickMusicFolder');
      if (res == null) {
        // 用户取消了选择
        if (mounted) setState(() => _scanning = false);
        return;
      }
      final uri = res['uri']?.toString() ?? '';
      _songs = _parseSongs(res['songs']);
      await _rebuildPlaylist();
      if (_songs.isEmpty) {
        _scanError = '该文件夹（及其子文件夹）下没有找到音频文件。';
        await _clearTreeUri();
      } else {
        await _saveTreeUri(uri);
      }
    } on PlatformException catch (e) {
      _scanError = '目录选择器打开失败：${e.code} ${e.message}';
    } catch (e) {
      _scanError = e.toString();
    }
    if (!mounted) return;
    setState(() => _scanning = false);
    await _resetPlayback();
  }

  /// 重新扫描已保存的目录（启动时自动调用，或手动刷新）
  Future<void> _rescan(String uri, {bool silent = false}) async {
    if (mounted) {
      setState(() {
        _scanning = true;
        if (!silent) _scanError = null;
      });
    }
    try {
      final res = await _safInvoke<Map<dynamic, dynamic>>(
        'rescanFolder',
        {'uri': uri},
      );
      _songs = _parseSongs(res?['songs']);
      await _rebuildPlaylist();
      if (_songs.isEmpty) {
        _scanError = '该文件夹（及其子文件夹）下没有找到音频文件。';
        await _clearTreeUri();
      }
    } catch (e) {
      _scanError = '重新扫描失败：$e';
    }
    if (!mounted) return;
    setState(() => _scanning = false);
    await _resetPlayback();
  }

  Future<void> _resetPlayback() async {
    _currentIndex.value = null;
    _loadError.value = null;
    _query = '';
    _searchCtrl.clear();
    try {
      await _player.stop();
    } catch (_) {}
  }

  /// 构建整张播放列表（一次性加载，切歌走 seek，实现秒切）
  Future<void> _rebuildPlaylist() async {
    _sources = _songs
        .map((s) => AudioSource.uri(
              Uri.parse(s.uri),
              tag: MediaItem(
                id: s.uri,
                title: _titleOf(s.name),
                album: '本地音乐',
              ),
            ))
        .toList();
    _playlistLoaded = false;
    await _applyMode();
  }

  Future<void> _applyMode() async {
    try {
      switch (_mode) {
        case PlayMode.loopAll:
          await _player.setShuffleModeEnabled(false);
          await _player.setLoopMode(LoopMode.all);
        case PlayMode.loopOne:
          await _player.setShuffleModeEnabled(false);
          await _player.setLoopMode(LoopMode.one);
        case PlayMode.shuffle:
          await _player.setLoopMode(LoopMode.all);
          await _player.setShuffleModeEnabled(true);
      }
    } catch (e) {
      debugPrint('应用播放模式失败：$e');
    }
  }

  void _toggleMode() {
    setState(() {
      _mode = PlayMode.values[(_mode.index + 1) % PlayMode.values.length];
    });
    unawaited(_applyMode());
    unawaited(_saveMode());
  }

  IconData get _modeIcon => switch (_mode) {
        PlayMode.loopAll => Icons.repeat,
        PlayMode.loopOne => Icons.repeat_one,
        PlayMode.shuffle => Icons.shuffle,
      };

  String get _modeLabel => switch (_mode) {
        PlayMode.loopAll => '列表循环',
        PlayMode.loopOne => '单曲循环',
        PlayMode.shuffle => '随机播放',
      };

  /// 搜索过滤后可见的歌曲下标（映射到 _songs 的真实下标）
  List<int> get _visibleIndices {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return List<int>.generate(_songs.length, (i) => i);
    return [
      for (var i = 0; i < _songs.length; i++)
        if (_titleOf(_songs[i].name).toLowerCase().contains(q)) i
    ];
  }

  /// 播放第 index 首（_songs 的下标）。先切换 UI，再加载音频。
  Future<void> _play(int index) async {
    if (index < 0 || index >= _songs.length) return;
    _currentIndex.value = index;
    _loadError.value = null;
    try {
      if (_playlistLoaded && _sources != null) {
        try {
          await _player.seek(Duration.zero, index: index);
        } catch (_) {
          await _loadSource(index);
        }
      } else {
        await _loadSource(index);
      }
      await _player.play();
    } catch (e) {
      _loadError.value = '无法播放：${_titleOf(_songs[index].name)}\n$e';
      _loading.value = false;
    }
  }

  Future<void> _loadSource(int index) async {
    if (_sources == null || _sources!.isEmpty) return;
    _loading.value = true;
    await _player
        .setAudioSources(
          _sources!,
          initialIndex: index,
          preload: false,
        )
        .timeout(const Duration(seconds: 20));
    _playlistLoaded = true;
    await _applyMode();
  }

  Future<void> _togglePlay() async {
    if (_player.playing) {
      await _player.pause();
    } else if (_currentIndex.value != null) {
      await _player.play();
    } else if (_songs.isNotEmpty) {
      await _play(0);
    }
  }

  void _next() {
    final i = _currentIndex.value;
    if (i == null) return;
    if (i < _songs.length - 1) {
      _play(i + 1);
    } else {
      _play(0); // 末尾回到第一首
    }
  }

  void _prev() {
    final i = _currentIndex.value;
    if (i == null) return;
    if (i > 0) {
      _play(i - 1);
    } else {
      try {
        _player.seek(Duration.zero);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _errSub?.cancel();
    _stateSub?.cancel();
    _indexSub?.cancel();
    _searchCtrl.dispose();
    _player.dispose();
    _currentIndex.dispose();
    _loading.dispose();
    _loadError.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('本地音乐'),
        actions: [
          if (_savedUri != null && _songs.isNotEmpty && !_scanning)
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: '重新扫描',
              onPressed: () => _rescan(_savedUri!),
            ),
          if (_songs.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Center(child: Text('${_songs.length} 首')),
            ),
        ],
      ),
      body: _buildBody(),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _scanning ? null : _pickAndScan,
        icon: const Icon(Icons.folder_open),
        label: Text(_songs.isEmpty ? '选择音乐文件夹' : '更换文件夹'),
      ),
      bottomNavigationBar: ValueListenableBuilder<int?>(
        valueListenable: _currentIndex,
        builder: (context, idx, _) =>
            idx == null ? const SizedBox.shrink() : _buildMiniPlayer(context, idx),
      ),
    );
  }

  Widget _buildBody() {
    if (_scanning) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('正在扫描音乐文件…'),
          ],
        ),
      );
    }
    if (_songs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.music_note, size: 64, color: Colors.grey),
              const SizedBox(height: 16),
              const Text('还没有添加音乐', style: TextStyle(fontSize: 18)),
              const SizedBox(height: 8),
              const Text(
                '点击下方按钮，选择存放音乐的文件夹',
                textAlign: TextAlign.center,
              ),
              if (_scanError != null) ...[
                const SizedBox(height: 16),
                Text('提示：$_scanError',
                    style: const TextStyle(color: Colors.redAccent),
                    textAlign: TextAlign.center),
              ],
            ],
          ),
        ),
      );
    }

    final visible = _visibleIndices;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: TextField(
            controller: _searchCtrl,
            onChanged: (v) => setState(() => _query = v),
            decoration: InputDecoration(
              hintText: '搜索歌曲',
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        _searchCtrl.clear();
                        setState(() => _query = '');
                      },
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? const Center(child: Text('没有匹配的歌曲'))
              : ValueListenableBuilder<int?>(
                  valueListenable: _currentIndex,
                  builder: (context, idx, _) => ListView.separated(
                    padding: const EdgeInsets.only(bottom: 96),
                    itemCount: visible.length,
                    separatorBuilder: (_, _) =>
                        const Divider(height: 1, color: Colors.white12),
                    itemBuilder: (context, vi) {
                      final i = visible[vi];
                      final song = _songs[i];
                      final u = Uri.tryParse(song.uri);
                      return ListTile(
                        leading: CircleAvatar(
                          backgroundColor: i == idx
                              ? Colors.deepPurple
                              : Colors.deepPurple.withValues(alpha: 0.35),
                          child: const Icon(Icons.music_note, color: Colors.white),
                        ),
                        title: Text(_titleOf(song.name),
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          u == null ? song.uri : '${u.scheme}://${u.host}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              const TextStyle(fontSize: 11, color: Colors.white38),
                        ),
                        selected: i == idx,
                        selectedTileColor:
                            Colors.deepPurple.withValues(alpha: 0.15),
                        onTap: () => _play(i),
                        onLongPress: () => _showSongDetail(context, song),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  /// 迷你播放器：点歌后立刻出现，加载中显示进度，出错时把原因显示在上方
  Widget _buildMiniPlayer(BuildContext context, int idx) {
    final song = _songs[idx];
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        border: const Border(top: BorderSide(color: Colors.white12)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: _loading,
              builder: (context, loading, _) => loading
                  ? const LinearProgressIndicator(minHeight: 2)
                  : const SizedBox.shrink(),
            ),
            // 错误信息（常驻，方便直接在手机上看到原因）
            ValueListenableBuilder<String?>(
              valueListenable: _loadError,
              builder: (context, err, _) {
                if (err == null) return const SizedBox.shrink();
                return Container(
                  width: double.infinity,
                  color: Colors.redAccent.withValues(alpha: 0.15),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Row(
                    children: [
                      const Icon(Icons.error_outline,
                          size: 16, color: Colors.redAccent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          err,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 11, color: Colors.redAccent),
                        ),
                      ),
                      TextButton(
                        onPressed: () => _showSongDetail(context, song, error: err),
                        child: const Text('详情'),
                      ),
                    ],
                  ),
                );
              },
            ),
            ListTile(
              leading: const CircleAvatar(
                backgroundColor: Colors.deepPurple,
                child: Icon(Icons.music_note, color: Colors.white),
              ),
              title: Text(_titleOf(song.name),
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: Icon(_modeIcon, size: 20),
                    tooltip: _modeLabel,
                    onPressed: _toggleMode,
                  ),
                  IconButton(
                      icon: const Icon(Icons.skip_previous), onPressed: _prev),
                  StreamBuilder<bool>(
                    stream: _player.playingStream,
                    builder: (_, s) => IconButton(
                      icon: Icon(s.data == true ? Icons.pause : Icons.play_arrow),
                      onPressed: _togglePlay,
                    ),
                  ),
                  IconButton(
                      icon: const Icon(Icons.skip_next), onPressed: _next),
                ],
              ),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => NowPlayingPage(
                    player: _player,
                    songs: _songs,
                    currentIndex: _currentIndex,
                    loading: _loading,
                    loadError: _loadError,
                    modeIcon: _modeIcon,
                    modeLabel: _modeLabel,
                    onToggleMode: _toggleMode,
                    onPlayIndex: _play,
                    onNext: _next,
                    onPrev: _prev,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 长按歌曲 / 点「详情」：显示完整 URI 和错误，便于排查
  void _showSongDetail(BuildContext context, Song song, {String? error}) {
    final text =
        '文件名：${song.name}\n\nURI：${song.uri}${error == null ? '' : '\n\n错误：$error'}';
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('歌曲信息'),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.of(ctx).pop();
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('已复制')));
            },
            child: const Text('复制'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

/// 全屏播放页
class NowPlayingPage extends StatelessWidget {
  final AudioPlayer player;
  final List<Song> songs;
  final ValueNotifier<int?> currentIndex;
  final ValueNotifier<bool> loading;
  final ValueNotifier<String?> loadError;
  final IconData modeIcon;
  final String modeLabel;
  final VoidCallback onToggleMode;
  final Future<void> Function(int) onPlayIndex;
  final VoidCallback onNext;
  final VoidCallback onPrev;

  const NowPlayingPage({
    super.key,
    required this.player,
    required this.songs,
    required this.currentIndex,
    required this.loading,
    required this.loadError,
    required this.modeIcon,
    required this.modeLabel,
    required this.onToggleMode,
    required this.onPlayIndex,
    required this.onNext,
    required this.onPrev,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('正在播放')),
      body: ValueListenableBuilder<int?>(
        valueListenable: currentIndex,
        builder: (context, idx, _) {
          if (idx == null || idx >= songs.length) {
            return const Center(child: Text('当前没有播放的歌曲'));
          }
          final song = songs[idx];
          final title = _titleOf(song.name);
          return Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: Container(
                      width: 320,
                      height: 320,
                      decoration: BoxDecoration(
                        color: Colors.deepPurple.withValues(alpha: 0.25),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: const Icon(Icons.music_note,
                          size: 120, color: Colors.white70),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleLarge,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 4),
                Text(
                  '第 ${idx + 1} / ${songs.length} 首',
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(color: Colors.white70),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                _Progress(player: player),
                ValueListenableBuilder<bool>(
                  valueListenable: loading,
                  builder: (_, l, _) => l
                      ? const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: CircularProgressIndicator(),
                        )
                      : const SizedBox.shrink(),
                ),
                ValueListenableBuilder<String?>(
                  valueListenable: loadError,
                  builder: (_, err, _) => err == null
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(err,
                              style: const TextStyle(
                                  color: Colors.redAccent, fontSize: 12),
                              textAlign: TextAlign.center),
                        ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      icon: Icon(modeIcon, size: 26),
                      tooltip: modeLabel,
                      onPressed: onToggleMode,
                    ),
                    IconButton(
                      icon: const Icon(Icons.skip_previous, size: 36),
                      onPressed: onPrev,
                    ),
                    StreamBuilder<bool>(
                      stream: player.playingStream,
                      builder: (_, s) => IconButton(
                        icon: Icon(
                          s.data == true
                              ? Icons.pause_circle_filled
                              : Icons.play_circle_filled,
                          size: 56,
                        ),
                        onPressed: () async {
                          if (player.playing) {
                            await player.pause();
                          } else {
                            await player.play();
                          }
                        },
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.skip_next, size: 36),
                      onPressed: onNext,
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 进度条 + 时间显示
class _Progress extends StatelessWidget {
  final AudioPlayer player;
  const _Progress({required this.player});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration?>(
      stream: player.durationStream,
      builder: (context, durSnap) {
        final duration = durSnap.data ?? Duration.zero;
        return StreamBuilder<Duration>(
          stream: player.positionStream,
          builder: (context, posSnap) {
            final position = posSnap.data ?? Duration.zero;
            final maxSec = duration.inSeconds.toDouble();
            final posSec = position.inSeconds.toDouble().clamp(0, maxSec);
            return Column(
              children: [
                Slider(
                  value: posSec.toDouble(),
                  max: maxSec <= 0 ? 1.0 : maxSec,
                  onChanged: (v) => player.seek(Duration(seconds: v.toInt())),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(_formatDuration(position)),
                    Text(_formatDuration(duration)),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }
}
