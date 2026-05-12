import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:audioplayers/audioplayers.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';

// ---------------------------------------------------------------------------
// Theme
// ---------------------------------------------------------------------------

const Color kOledBlack = Color(0xFF000000);
const Color kMikuGreen = Color(0xFF39C5BB);

// ---------------------------------------------------------------------------
// Data: permission + local song scan (Android-focused)
// ---------------------------------------------------------------------------

class LocalAudioRepository {
  LocalAudioRepository({OnAudioQuery? audioQuery})
      : _query = audioQuery ?? OnAudioQuery();

  final OnAudioQuery _query;

  Future<bool> _ensureAndroidAudioPermission() async {
    if (!Platform.isAndroid) return false;

    final sdk = (await DeviceInfoPlugin().androidInfo).version.sdkInt;

    // Android 13+ (API 33): READ_MEDIA_AUDIO 映射为 Permission.audio
    final Permission primary =
        sdk >= 33 ? Permission.audio : Permission.storage;

    var status = await primary.status;
    if (status.isGranted) return true;

    status = await primary.request();
    if (status.isGranted) return true;

    if (status.isPermanentlyDenied || status.isDenied) {
      // Caller shows dialog → openAppSettings()
      return false;
    }
    return false;
  }

  /// Returns empty list if permission denied or not Android.
  Future<List<SongModel>> loadSongs() async {
    if (!Platform.isAndroid) return [];

    final ok = await _ensureAndroidAudioPermission();
    if (!ok) return [];

    final songs = await _query.querySongs(
      sortType: null,
      orderType: OrderType.ASC_OR_SMALLER,
      uriType: UriType.EXTERNAL,
      ignoreCase: true,
    );
    return songs;
  }
}

// ---------------------------------------------------------------------------
// Data: system gallery videos (photo_manager)
// ---------------------------------------------------------------------------

class LocalVideoRepository {
  /// 扫描系统相册/媒体库中的视频。需相册权限（Android 13+ 为 READ_MEDIA_VIDEO）。
  Future<List<AssetEntity>> loadVideos() async {
    if (!Platform.isAndroid && !Platform.isIOS) return [];

    final PermissionState state = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.video,
          mediaLocation: false,
        ),
      ),
    );
    if (!state.hasAccess) return [];

    final List<AssetPathEntity> paths = await PhotoManager.getAssetPathList(
      type: RequestType.video,
      onlyAll: true,
    );
    if (paths.isEmpty) return [];

    final AssetPathEntity root = paths.first;
    final int count = await root.assetCountAsync;
    if (count <= 0) return [];

    return root.getAssetListPaged(page: 0, size: count);
  }
}

// ---------------------------------------------------------------------------
// Playback (audioplayers) — logic separated from widgets
// ---------------------------------------------------------------------------

class AudioPlaybackController {
  AudioPlaybackController() : _player = AudioPlayer();

  final AudioPlayer _player;

  final ValueNotifier<bool> playing = ValueNotifier(false);
  final ValueNotifier<Duration> position = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration?> duration = ValueNotifier(null);

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<PlayerState>? _stateSub;

  Future<void> attachListeners() async {
    await _posSub?.cancel();
    await _durSub?.cancel();
    await _stateSub?.cancel();

    _stateSub = _player.onPlayerStateChanged.listen((state) {
      playing.value = state == PlayerState.playing;
    });

    _posSub = _player.onPositionChanged.listen((d) {
      position.value = d;
    });

    _durSub = _player.onDurationChanged.listen((d) {
      duration.value = d;
    });
  }

  Future<void> playSong(SongModel song) async {
    final path = song.data;
    if (path.isEmpty) return;

    await attachListeners();
    await _player.stop();
    await _player.setReleaseMode(ReleaseMode.stop);
    await _player.setSource(DeviceFileSource(path));
    await _player.resume();
  }

  Future<void> togglePlayPause() async {
    if (playing.value) {
      await _player.pause();
    } else {
      await _player.resume();
    }
  }

  Future<void> seek(Duration target) => _player.seek(target);

  Future<void> pause() => _player.pause();

  Future<void> dispose() async {
    await _posSub?.cancel();
    await _durSub?.cancel();
    await _stateSub?.cancel();
    await _player.dispose();
    playing.dispose();
    position.dispose();
    duration.dispose();
  }
}

String formatMmSs(Duration d) {
  final totalSeconds = d.inSeconds.clamp(0, 24 * 3600);
  final m = (totalSeconds ~/ 60).toString().padLeft(2, '0');
  final s = (totalSeconds % 60).toString().padLeft(2, '0');
  return '$m:$s';
}

/// [photo_manager] 中视频的 [AssetEntity.duration] 单位为秒。
String formatVideoDurationSeconds(int seconds) {
  if (seconds <= 0) return '--:--';
  final m = seconds ~/ 60;
  final s = seconds % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

// ---------------------------------------------------------------------------
// App root
// ---------------------------------------------------------------------------

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AmsrApp());
}

class AmsrApp extends StatelessWidget {
  const AmsrApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Project AMSR',
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: kOledBlack,
        colorScheme: const ColorScheme.dark(
          primary: kMikuGreen,
          surface: kOledBlack,
          onSurface: Colors.white,
        ),
        useMaterial3: true,
      ),
      home: const LibraryShell(),
    );
  }
}

// ---------------------------------------------------------------------------
// Shell: audio / video libraries + bottom navigation
// ---------------------------------------------------------------------------

class LibraryShell extends StatefulWidget {
  const LibraryShell({super.key});

  @override
  State<LibraryShell> createState() => _LibraryShellState();
}

class _LibraryShellState extends State<LibraryShell>
    with SingleTickerProviderStateMixin {
  final LocalAudioRepository _repo = LocalAudioRepository();
  final LocalVideoRepository _videoRepo = LocalVideoRepository();
  late Future<List<SongModel>> _songsFuture;
  late Future<List<AssetEntity>> _videosFuture;

  int _navIndex = 0;
  late AnimationController _breath;

  @override
  void initState() {
    super.initState();
    _songsFuture = _repo.loadSongs();
    _videosFuture = _videoRepo.loadVideos();
    _breath = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  Future<void> _reloadVideos() async {
    setState(() {
      _videosFuture = _videoRepo.loadVideos();
    });
  }

  Future<void> _onVideoPermissionDeniedFlow() async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF121212),
        title: const Text('需要相册/视频权限'),
        content: const Text(
          '请在系统设置中允许访问「照片与视频」或「视频」，以便扫描设备中的视频。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kMikuGreen),
            onPressed: () async {
              Navigator.pop(ctx);
              await openAppSettings();
            },
            child: const Text('打开设置'),
          ),
        ],
      ),
    );
  }

  Future<void> _reloadLibrary() async {
    setState(() {
      _songsFuture = _repo.loadSongs();
    });
  }

  Future<void> _onPermissionDeniedFlow() async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF121212),
        title: const Text('需要音频权限'),
        content: const Text(
          '请在系统设置中允许「音乐与音频」或存储读取权限，以便扫描本地曲库。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kMikuGreen),
            onPressed: () async {
              Navigator.pop(ctx);
              await openAppSettings();
            },
            child: const Text('打开设置'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kOledBlack,
      body: SafeArea(
        child: IndexedStack(
          index: _navIndex,
          children: [
            LibraryGridPage(
              songsFuture: _songsFuture,
              onRetry: _reloadLibrary,
              onOpenSettingsPrompt: _onPermissionDeniedFlow,
            ),
            VideoLibraryPage(
              videosFuture: _videosFuture,
              onRetry: _reloadVideos,
              onOpenSettingsPrompt: _onVideoPermissionDeniedFlow,
            ),
            const _PlaceholderPage(label: 'COLLECTIONS'),
            const _PlaceholderPage(label: 'SETTINGS'),
          ],
        ),
      ),
      bottomNavigationBar: _JhentaiStyleNavBar(
        currentIndex: _navIndex,
        breath: _breath,
        onChanged: (i) => setState(() => _navIndex = i),
      ),
    );
  }
}

class _PlaceholderPage extends StatelessWidget {
  const _PlaceholderPage({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Text(
        label,
        style: GoogleFonts.oswald(
          fontSize: 22,
          color: Colors.white24,
          letterSpacing: 4,
        ),
      ),
    );
  }
}

class _JhentaiStyleNavBar extends StatelessWidget {
  const _JhentaiStyleNavBar({
    required this.currentIndex,
    required this.breath,
    required this.onChanged,
  });

  final int currentIndex;
  final AnimationController breath;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    // 无阴影、纯黑底、选中项带初音绿「呼吸」背光
    return Material(
      color: kOledBlack,
      elevation: 0,
      shadowColor: Colors.transparent,
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 64,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _NavPill(
                icon: Icons.music_note_rounded,
                selected: currentIndex == 0,
                breath: breath,
                onTap: () => onChanged(0),
              ),
              _NavPill(
                icon: Icons.movie_outlined,
                selected: currentIndex == 1,
                breath: breath,
                onTap: () => onChanged(1),
              ),
              _NavPill(
                icon: Icons.bookmark_outline_rounded,
                selected: currentIndex == 2,
                breath: breath,
                onTap: () => onChanged(2),
              ),
              _NavPill(
                icon: Icons.tune_rounded,
                selected: currentIndex == 3,
                breath: breath,
                onTap: () => onChanged(3),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavPill extends StatelessWidget {
  const _NavPill({
    required this.icon,
    required this.selected,
    required this.breath,
    required this.onTap,
  });

  final IconData icon;
  final bool selected;
  final AnimationController breath;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedBuilder(
        animation: breath,
        builder: (context, child) {
          final t = selected ? (0.55 + 0.45 * breath.value) : 0.0;
          final glow = kMikuGreen.withOpacity(0.18 * t);
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: selected
                  ? kMikuGreen.withOpacity(0.10 + 0.08 * t)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(999),
              boxShadow: [
                if (selected)
                  BoxShadow(
                    color: glow,
                    blurRadius: 18,
                    spreadRadius: 2,
                  ),
              ],
            ),
            child: Icon(
              icon,
              size: 26,
              color: selected ? kMikuGreen : Colors.white38,
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Library page: FutureBuilder + list rows
// ---------------------------------------------------------------------------

class LibraryGridPage extends StatelessWidget {
  const LibraryGridPage({
    super.key,
    required this.songsFuture,
    required this.onRetry,
    required this.onOpenSettingsPrompt,
  });

  final Future<List<SongModel>> songsFuture;
  final Future<void> Function() onRetry;
  final Future<void> Function() onOpenSettingsPrompt;

  void _openPlayer(
    BuildContext context,
    List<SongModel> songs,
    int index,
  ) {
    if (index < 0 || index >= songs.length) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => NowPlayingPage(
          queue: songs,
          initialIndex: index,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<SongModel>>(
      future: songsFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(
            child: CircularProgressIndicator(color: kMikuGreen, strokeWidth: 2),
          );
        }

        if (snapshot.hasError) {
          return _MessagePane(
            title: '加载失败',
            detail: '${snapshot.error}',
            actionLabel: '重试',
            onAction: onRetry,
          );
        }

        final songs = snapshot.data ?? [];

        if (!Platform.isAndroid) {
          return const _MessagePane(
            title: '仅支持 Android',
            detail: 'on_audio_query 本地扫描当前示例仅针对 Android 设备。',
          );
        }

        if (songs.isEmpty) {
          // 可能是无权限或无音频文件
          return _MessagePane(
            title: '曲库为空',
            detail: '未扫描到音频，或尚未授予权限。授予权限后点击重试。',
            actionLabel: '重试',
            onAction: onRetry,
            secondaryLabel: '去设置',
            onSecondary: onOpenSettingsPrompt,
          );
        }

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                child: Text(
                  'LIBRARY',
                  style: GoogleFonts.oswald(
                    fontSize: 40,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    letterSpacing: 2,
                  ),
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 24),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final song = songs[index];
                    return _SongListTile(
                      song: song,
                      onTap: () => _openPlayer(context, songs, index),
                    );
                  },
                  childCount: songs.length,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SongListTile extends StatelessWidget {
  const _SongListTile({required this.song, required this.onTap});

  final SongModel song;
  final VoidCallback onTap;

  static const double _thumb = 56;

  @override
  Widget build(BuildContext context) {
    final artist = (song.artist == null || song.artist!.trim().isEmpty)
        ? '<unknown>'
        : song.artist!;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        splashColor: kMikuGreen.withOpacity(0.15),
        highlightColor: kMikuGreen.withOpacity(0.06),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: _thumb,
                  height: _thumb,
                  child: QueryArtworkWidget(
                    id: song.id,
                    type: ArtworkType.AUDIO,
                    artworkWidth: 200,
                    artworkHeight: 200,
                    artworkFit: BoxFit.cover,
                    format: ArtworkFormat.JPEG,
                    quality: 90,
                    nullArtworkWidget: Container(
                      color: const Color(0xFF141414),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.music_note_rounded,
                        color: kMikuGreen.withOpacity(0.7),
                        size: 28,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      song.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: Colors.white.withOpacity(0.22),
                size: 22,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Video library: FutureBuilder + list (photo_manager)
// ---------------------------------------------------------------------------

class VideoLibraryPage extends StatelessWidget {
  const VideoLibraryPage({
    super.key,
    required this.videosFuture,
    required this.onRetry,
    required this.onOpenSettingsPrompt,
  });

  final Future<List<AssetEntity>> videosFuture;
  final Future<void> Function() onRetry;
  final Future<void> Function() onOpenSettingsPrompt;

  void _openPlayer(BuildContext context, AssetEntity asset) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SimpleVideoPlayerPage(asset: asset),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<AssetEntity>>(
      future: videosFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(
            child: CircularProgressIndicator(color: kMikuGreen, strokeWidth: 2),
          );
        }

        if (snapshot.hasError) {
          return _MessagePane(
            title: '视频加载失败',
            detail: '${snapshot.error}',
            actionLabel: '重试',
            onAction: onRetry,
          );
        }

        final videos = snapshot.data ?? [];

        if (!Platform.isAndroid && !Platform.isIOS) {
          return const _MessagePane(
            title: '当前平台不支持',
            detail: '视频扫描依赖系统相册接口，请在 Android 或 iOS 设备上使用。',
          );
        }

        if (videos.isEmpty) {
          return _MessagePane(
            title: '未发现视频',
            detail: '未扫描到本地视频，或未授予相册/视频访问权限。',
            actionLabel: '重试',
            onAction: onRetry,
            secondaryLabel: '去设置',
            onSecondary: onOpenSettingsPrompt,
          );
        }

        return CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                child: Text(
                  'VIDEO',
                  style: GoogleFonts.oswald(
                    fontSize: 40,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    letterSpacing: 2,
                  ),
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 24),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final asset = videos[index];
                    return _VideoListTile(
                      asset: asset,
                      onTap: () => _openPlayer(context, asset),
                    );
                  },
                  childCount: videos.length,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _VideoListTile extends StatelessWidget {
  const _VideoListTile({required this.asset, required this.onTap});

  final AssetEntity asset;
  final VoidCallback onTap;

  static const double _thumb = 56;

  @override
  Widget build(BuildContext context) {
    final raw = asset.title;
    final title = (raw != null && raw.trim().isNotEmpty) ? raw : '未命名视频';

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        splashColor: kMikuGreen.withOpacity(0.15),
        highlightColor: kMikuGreen.withOpacity(0.06),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: _thumb,
                  height: _thumb,
                  child: _VideoThumbFuture(asset: asset),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      formatVideoDurationSeconds(asset.duration),
                      maxLines: 1,
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: Colors.white.withOpacity(0.22),
                size: 22,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _VideoThumbFuture extends StatelessWidget {
  const _VideoThumbFuture({required this.asset});

  final AssetEntity asset;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: asset.thumbnailDataWithSize(const ThumbnailSize(200, 200)),
      builder: (context, snapshot) {
        final data = snapshot.data;
        if (snapshot.connectionState == ConnectionState.done &&
            data != null &&
            data.isNotEmpty) {
          return Image.memory(data, fit: BoxFit.cover, gaplessPlayback: true);
        }
        if (snapshot.hasError) {
          return Container(
            color: const Color(0xFF141414),
            alignment: Alignment.center,
            child: const Icon(
              Icons.broken_image_outlined,
              color: Colors.white24,
            ),
          );
        }
        return Container(
          color: const Color(0xFF141414),
          alignment: Alignment.center,
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: kMikuGreen.withOpacity(0.6),
            ),
          ),
        );
      },
    );
  }
}

class SimpleVideoPlayerPage extends StatefulWidget {
  const SimpleVideoPlayerPage({super.key, required this.asset});

  final AssetEntity asset;

  @override
  State<SimpleVideoPlayerPage> createState() => _SimpleVideoPlayerPageState();
}

class _SimpleVideoPlayerPageState extends State<SimpleVideoPlayerPage> {
  VideoPlayerController? _controller;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  Future<void> _prepare() async {
    try {
      final file = await widget.asset.file;
      if (!mounted) return;
      if (file == null) {
        setState(() => _failed = true);
        return;
      }
      final c = VideoPlayerController.file(file);
      await c.initialize();
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() => _controller = c);
      await c.play();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.close_rounded, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          widget.asset.title ?? '视频',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white, fontSize: 16),
        ),
      ),
      body: _failed
          ? const Center(
              child: Text(
                '无法打开该视频',
                style: TextStyle(color: Colors.white54),
              ),
            )
          : _controller == null || !_controller!.value.isInitialized
              ? const Center(
                  child: CircularProgressIndicator(color: kMikuGreen),
                )
              : Center(
                  child: AspectRatio(
                    aspectRatio: _controller!.value.aspectRatio,
                    child: VideoPlayer(_controller!),
                  ),
                ),
    );
  }
}

class _MessagePane extends StatelessWidget {
  const _MessagePane({
    required this.title,
    required this.detail,
    this.actionLabel,
    this.onAction,
    this.secondaryLabel,
    this.onSecondary,
  });

  final String title;
  final String detail;
  final String? actionLabel;
  final Future<void> Function()? onAction;
  final String? secondaryLabel;
  final Future<void> Function()? onSecondary;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(title,
              style:
                  const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
          const SizedBox(height: 12),
          Text(
            detail,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white54, height: 1.4),
          ),
          const SizedBox(height: 20),
          if (actionLabel != null && onAction != null)
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: kMikuGreen),
              onPressed: () async => onAction!(),
              child: Text(actionLabel!),
            ),
          if (secondaryLabel != null && onSecondary != null) ...[
            const SizedBox(height: 12),
            TextButton(
              onPressed: () async => onSecondary!(),
              child: Text(secondaryLabel!),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Now playing: BackdropFilter blur 40 + pills + slider + sleep timer
// ---------------------------------------------------------------------------

class NowPlayingPage extends StatefulWidget {
  const NowPlayingPage({
    super.key,
    required this.queue,
    required this.initialIndex,
  });

  final List<SongModel> queue;
  final int initialIndex;

  @override
  State<NowPlayingPage> createState() => _NowPlayingPageState();
}

class _NowPlayingPageState extends State<NowPlayingPage> {
  final AudioPlaybackController _ctrl = AudioPlaybackController();

  late int _queueIndex;

  Timer? _sleepTimer;
  Duration? _sleepRemaining;

  bool _sliderDragging = false;
  double _sliderDraft = 0;

  SongModel get _currentSong => widget.queue[_queueIndex];

  @override
  void initState() {
    super.initState();
    _queueIndex = widget.initialIndex.clamp(0, widget.queue.length - 1);
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    await _ctrl.playSong(_currentSong);
  }

  Future<void> _playIndex(int i) async {
    if (i < 0 || i >= widget.queue.length) return;
    setState(() {
      _queueIndex = i;
      _sliderDragging = false;
      _sliderDraft = 0;
    });
    await _ctrl.playSong(_currentSong);
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    unawaited(_ctrl.dispose());
    super.dispose();
  }

  void _cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepRemaining = null;
    if (mounted) setState(() {});
  }

  void _armSleepTimer(Duration total) {
    _sleepTimer?.cancel();
    final deadline = DateTime.now().add(total);
    _sleepRemaining = total;
    setState(() {});

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      final left = deadline.difference(DateTime.now());
      if (!mounted) return;
      if (left.inSeconds <= 0) {
        timer.cancel();
        _sleepTimer = null;
        _sleepRemaining = null;
        await _ctrl.pause();
        setState(() {});
        return;
      }
      setState(() => _sleepRemaining = left);
    });
  }

  Future<void> _pickSleep(BuildContext context) async {
    final choice = await showModalBottomSheet<Duration?>(
      context: context,
      backgroundColor: const Color(0xFF0A0A0A),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              const Text('睡眠定时',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              ListTile(
                title: const Text('关闭定时器'),
                onTap: () => Navigator.pop(ctx, Duration.zero),
              ),
              for (final d in const [
                Duration(minutes: 5),
                Duration(minutes: 10),
                Duration(minutes: 15),
                Duration(minutes: 30),
                Duration(minutes: 60),
              ])
                ListTile(
                  title: Text('${d.inMinutes} 分钟'),
                  onTap: () => Navigator.pop(ctx, d),
                ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );

    if (!mounted) return;
    if (choice == null) return;
    if (choice == Duration.zero) {
      _cancelSleepTimer();
    } else {
      _armSleepTimer(choice);
    }
  }

  Widget _pillButton({
    required double width,
    required double height,
    required IconData icon,
    required VoidCallback onTap,
    bool primary = false,
  }) {
    final radius = height / 2;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(radius),
        child: Ink(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: primary ? kMikuGreen : const Color(0xFF1C1C1C),
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: Colors.white12),
          ),
          child: Icon(icon, color: Colors.white, size: primary ? 38 : 28),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final song = _currentSong;

    return Scaffold(
      backgroundColor: kOledBlack,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 底层封面（供 BackdropFilter 取样）
          Positioned.fill(
            child: QueryArtworkWidget(
              id: song.id,
              type: ArtworkType.AUDIO,
              artworkWidth: 1200,
              artworkHeight: 1200,
              artworkFit: BoxFit.cover,
              format: ArtworkFormat.JPEG,
              quality: 100,
              nullArtworkWidget: Container(color: const Color(0xFF050505)),
            ),
          ),
          // 40px 深度毛玻璃
          Positioned.fill(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 40, sigmaY: 40),
              child: Container(color: Colors.black.withOpacity(0.45)),
            ),
          ),

          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.expand_more_rounded, size: 32),
                        color: Colors.white,
                        onPressed: () => Navigator.pop(context),
                      ),
                      const Spacer(),
                      if (_sleepRemaining != null)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text(
                            '剩 ${formatMmSs(_sleepRemaining!)}',
                            style: const TextStyle(
                                color: Colors.white54, fontSize: 12),
                          ),
                        ),
                      IconButton(
                        tooltip: '睡眠定时',
                        icon: const Icon(Icons.timer_outlined),
                        color: kMikuGreen,
                        onPressed: () => _pickSleep(context),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(20),
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: QueryArtworkWidget(
                        id: song.id,
                        type: ArtworkType.AUDIO,
                        artworkWidth: 900,
                        artworkHeight: 900,
                        artworkFit: BoxFit.cover,
                        format: ArtworkFormat.JPEG,
                        quality: 100,
                        nullArtworkWidget: Container(
                          color: const Color(0xFF121212),
                          alignment: Alignment.center,
                          child: Icon(Icons.album_rounded,
                              size: 120, color: kMikuGreen.withOpacity(0.75)),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Column(
                    children: [
                      Text(
                        song.title,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        song.artist ?? '<unknown>',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white54),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 22),
                  child: ValueListenableBuilder<Duration>(
                    valueListenable: _ctrl.position,
                    builder: (context, pos, _) {
                      return ValueListenableBuilder<Duration?>(
                        valueListenable: _ctrl.duration,
                        builder: (context, dur, __) {
                          final total = dur ?? Duration.zero;
                          final maxMs = total.inMilliseconds <= 0
                              ? 1
                              : total.inMilliseconds;
                          final live = pos.inMilliseconds / maxMs;
                          final value = _sliderDragging
                              ? _sliderDraft
                              : live.clamp(0.0, 1.0);

                          return Column(
                            children: [
                              Slider(
                                value: value,
                                onChangeStart: (_) {
                                  _sliderDragging = true;
                                  _sliderDraft = value;
                                  setState(() {});
                                },
                                onChanged: (v) {
                                  _sliderDragging = true;
                                  _sliderDraft = v;
                                  setState(() {});
                                },
                                onChangeEnd: (v) async {
                                  final ms = (v * maxMs).round();
                                  await _ctrl.seek(Duration(milliseconds: ms));
                                  _sliderDragging = false;
                                  setState(() {});
                                },
                                activeColor: kMikuGreen,
                                inactiveColor: Colors.white12,
                              ),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    formatMmSs(_sliderDragging
                                        ? Duration(
                                            milliseconds:
                                                (_sliderDraft * maxMs).round())
                                        : pos),
                                    style: const TextStyle(
                                        color: Colors.white38, fontSize: 12),
                                  ),
                                  Text(
                                    formatMmSs(total),
                                    style: const TextStyle(
                                        color: Colors.white38, fontSize: 12),
                                  ),
                                ],
                              ),
                            ],
                          );
                        },
                      );
                    },
                  ),
                ),
                const SizedBox(height: 10),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _ctrl.playing,
                    builder: (context, isPlaying, _) {
                      return Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          _pillButton(
                            width: 88,
                            height: 52,
                            icon: Icons.skip_previous_rounded,
                            onTap: () => _playIndex(_queueIndex - 1),
                          ),
                          _pillButton(
                            width: 132,
                            height: 60,
                            icon: isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            primary: true,
                            onTap: () => _ctrl.togglePlayPause(),
                          ),
                          _pillButton(
                            width: 88,
                            height: 52,
                            icon: Icons.skip_next_rounded,
                            onTap: () => _playIndex(_queueIndex + 1),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
