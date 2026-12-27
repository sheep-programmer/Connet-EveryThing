enum FrameProfile {
  automatic('自动适应'),
  economy('节省流量'),
  balanced('均衡'),
  detail('文字优先');

  const FrameProfile(this.label);
  final String label;
}

class FramePacing {
  FrameProfile profile = FrameProfile.automatic;
  int _level = 1, _fast = 0, latency = 0, received = 0, losses = 0;
  int get level => switch (profile) {
    FrameProfile.automatic => _level,
    FrameProfile.economy => 0,
    FrameProfile.balanced => 1,
    FrameProfile.detail => 2,
  };
  int get budget => const [260000, 700000, 1100000][level];
  int get ticks =>
      losses == 0 ? const [6, 3, 2][level] : (5 << (losses - 1).clamp(0, 3));
  void record(int ms, int bytes) {
    latency = latency == 0 ? ms : (latency * 0.7 + ms * 0.3).round();
    received += bytes;
    losses = 0;
    if (ms > 950 || latency > 850) {
      _level = 0;
      _fast = 0;
    } else if (ms < 350 && latency < 440) {
      if (++_fast >= 5) {
        _level = (_level + 1).clamp(0, 2);
        _fast = 0;
      }
    } else {
      _fast = 0;
      if (_level == 2 && latency > 600) _level = 1;
    }
  }

  void missed() {
    losses++;
    _fast = 0;
    _level = 0;
  }
}
