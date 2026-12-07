/// Memory sync event model — re-exported from [MemorySyncEvent] so the
/// sync subsystem has one stable import path per concern.
library;

export 'memory_sync_stamp.dart'
    show ListEquality, MemoryClock, MemorySyncEvent, SyncOpKind, SyncStamp;
