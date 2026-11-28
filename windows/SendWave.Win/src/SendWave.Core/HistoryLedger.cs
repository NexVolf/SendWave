namespace SendWave.Core;

public sealed class HistoryLedger
{
    private readonly List<HistoryEvent> _events = [];
    private readonly int _maxEntries;

    public IReadOnlyList<HistoryEvent> Events => _events;

    public HistoryLedger(int maxEntries = 200)
    {
        _maxEntries = Math.Max(16, maxEntries);
    }

    public bool Merge(HistoryEvent candidate)
    {
        int idx = _events.FindIndex(e => e.EventId == candidate.EventId);
        if (idx >= 0)
        {
            var existing = _events[idx];
            bool newer = candidate.LogicalClock > existing.LogicalClock ||
                (candidate.LogicalClock == existing.LogicalClock &&
                 string.CompareOrdinal(candidate.DeviceId, existing.DeviceId) > 0);
            if (!newer) return false;
            _events[idx] = candidate;
        }
        else
        {
            _events.Add(candidate);
        }

        _events.Sort((a, b) =>
        {
            int wt = b.WallTimeMs.CompareTo(a.WallTimeMs);
            if (wt != 0) return wt;
            int lc = b.LogicalClock.CompareTo(a.LogicalClock);
            return lc != 0 ? lc : string.CompareOrdinal(b.DeviceId, a.DeviceId);
        });

        if (_events.Count > _maxEntries)
        {
            _events.RemoveRange(_maxEntries, _events.Count - _maxEntries);
        }
        return true;
    }
}

public sealed class FrameBudgetMonitor
{
    private readonly double _budgetMs;
    private readonly long _windowMs;
    private long _overrunStartMs;

    public bool AutoDowngradedToBloom { get; private set; }
    public double LastFrameMs { get; private set; }

    public FrameBudgetMonitor(double budgetMs = 8.0, long windowMs = 2000)
    {
        _budgetMs = budgetMs;
        _windowMs = windowMs;
    }

    public void Reset()
    {
        _overrunStartMs = 0;
        AutoDowngradedToBloom = false;
        LastFrameMs = 0;
    }

    public bool RecordFrame(double frameMs, long nowMs)
    {
        LastFrameMs = frameMs;
        if (frameMs > _budgetMs)
        {
            if (_overrunStartMs == 0) _overrunStartMs = nowMs;
            else if (nowMs - _overrunStartMs >= _windowMs) AutoDowngradedToBloom = true;
        }
        else
        {
            _overrunStartMs = 0;
        }
        return AutoDowngradedToBloom;
    }
}

public static class CapabilityPolicy
{
    public static PortalAnimMode EffectiveMode(
        PortalAnimMode requested,
        bool gpuLiquidCapable,
        bool batterySaver,
        bool reduceMotion,
        bool budgetDowngraded)
    {
        if (requested == PortalAnimMode.LiquidGlassMerge &&
            (!gpuLiquidCapable || batterySaver || reduceMotion || budgetDowngraded))
        {
            return PortalAnimMode.AuroraIsland;
        }
        return requested;
    }
}

