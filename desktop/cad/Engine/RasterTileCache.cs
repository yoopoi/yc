namespace CadRasterService;

internal readonly record struct TileCoordinate(int Z, int X, int Y);

// Encoded tile bytes only (each format owns an independent cache).
// Scopes identify immutable render state without retaining its geometry.
// Returned byte arrays are shared and must not be modified by callers.
internal sealed class RasterTileCache(int maxTiles = 2048, long maxBytes = 64 * 1024 * 1024) : IDisposable
{
    internal sealed class Scope { internal volatile bool Retired; internal volatile bool RejectRequests; }
    private readonly record struct Key(Scope Scope, TileCoordinate Tile);
    private sealed record Entry(Key Key, byte[] Bytes);
    private sealed class Pending
    {
        public readonly TaskCompletionSource<byte[]> Result = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly CancellationTokenSource _cancellation = new();
        private readonly object _gate = new();
        private bool _disposed;
        public CancellationToken Token => _cancellation.Token;
        public int Waiters;
        public void Cancel() { lock (_gate) { if (!_disposed) _cancellation.Cancel(); } }
        public void Dispose() { lock (_gate) { _disposed = true; _cancellation.Dispose(); } }
    }

    private readonly object _gate = new();
    private readonly Dictionary<Key, LinkedListNode<Entry>> _entries = [];
    private readonly LinkedList<Entry> _lru = [];
    private readonly Dictionary<Key, Pending> _pending = [];
    private long _bytes;
    private bool _disposed;
    internal (int Tiles, long Bytes, int Pending) Statistics
    {
        get { lock (_gate) return (_entries.Count, _bytes, _pending.Count); }
    }

    public Task<byte[]> GetOrCreateAsync(Scope scope, TileCoordinate tile,
        Func<CancellationToken, Task<byte[]>> render, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var key = new Key(scope, tile);
        Pending pending;
        bool start;
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (scope.RejectRequests) throw new ObjectSceneVersionException();
            if (_entries.TryGetValue(key, out var cached))
            {
                _lru.Remove(cached);
                _lru.AddFirst(cached);
                return Task.FromResult(cached.Value.Bytes);
            }
            start = !_pending.TryGetValue(key, out pending!);
            if (start) _pending.Add(key, pending = new Pending());
            pending.Waiters++;
        }
        if (start) _ = ProduceAsync(key, pending, render);
        return WaitAsync(key, pending, cancellationToken);
    }

    private async Task<byte[]> WaitAsync(Key key, Pending pending, CancellationToken cancellationToken)
    {
        try { return await pending.Result.Task.WaitAsync(cancellationToken).ConfigureAwait(false); }
        finally
        {
            var cancel = false;
            lock (_gate)
            {
                // One canceled HTTP request must not cancel another caller's render.
                if (--pending.Waiters == 0 && IsCurrent(key, pending))
                {
                    _pending.Remove(key);
                    cancel = true;
                }
            }
            if (cancel) pending.Cancel();
        }
    }

    private async Task ProduceAsync(Key key, Pending pending, Func<CancellationToken, Task<byte[]>> render)
    {
        try
        {
            var png = await render(pending.Token).ConfigureAwait(false);
            lock (_gate)
            {
                if (IsCurrent(key, pending))
                {
                    _pending.Remove(key);
                    if (!key.Scope.Retired) Add(key, png);
                }
            }
            pending.Result.TrySetResult(png);
        }
        catch (OperationCanceledException)
        {
            RemovePending(key, pending);
            pending.Result.TrySetCanceled();
        }
        catch (Exception error)
        {
            RemovePending(key, pending);
            pending.Result.TrySetException(error);
            _ = pending.Result.Task.Exception; // Observe faults even if all callers left.
        }
        finally { pending.Dispose(); }
    }

    private bool IsCurrent(Key key, Pending pending) =>
        _pending.TryGetValue(key, out var current) && ReferenceEquals(current, pending);

    private void RemovePending(Key key, Pending pending)
    {
        lock (_gate) { if (IsCurrent(key, pending)) _pending.Remove(key); }
    }

    private void Add(Key key, byte[] bytes)
    {
        if (maxTiles <= 0 || bytes.LongLength > maxBytes) return;
        while (_lru.Last is { } last && (_entries.Count >= maxTiles || _bytes + bytes.LongLength > maxBytes))
            Remove(last);
        var node = _lru.AddFirst(new Entry(key, bytes));
        _entries.Add(key, node);
        _bytes += bytes.LongLength;
    }

    private void Remove(LinkedListNode<Entry> node)
    {
        _entries.Remove(node.Value.Key);
        _lru.Remove(node);
        _bytes -= node.Value.Bytes.LongLength;
    }

    // Retain completed, unaffected tiles under the new scope. Old renders can never
    // populate the new scene; cancelPending also frees workers for its new tiles.
    public void ReplaceScope(Scope previous, Scope? next = null, Func<TileCoordinate, bool>? reusable = null,
        bool cancelPending = false)
    {
        Pending[] obsolete = [];
        lock (_gate)
        {
            previous.Retired = true;
            if (cancelPending)
            {
                previous.RejectRequests = true;
                var keys = _pending.Keys.Where(key => ReferenceEquals(key.Scope, previous)).ToArray();
                obsolete = keys.Select(key => _pending[key]).ToArray();
                foreach (var key in keys) _pending.Remove(key);
            }
            for (var node = _lru.First; node is not null;)
            {
                var following = node.Next;
                if (ReferenceEquals(node.Value.Key.Scope, previous))
                {
                    if (next is not null && reusable?.Invoke(node.Value.Key.Tile) == true)
                    {
                        _entries.Remove(node.Value.Key);
                        var key = new Key(next, node.Value.Key.Tile);
                        node.Value = new Entry(key, node.Value.Bytes);
                        _entries.Add(key, node);
                    }
                    else Remove(node);
                }
                node = following;
            }
        }
        // Release the cache lock before cancellation invokes render callbacks.
        // Old HTTP clients receive the existing revision-conflict response.
        foreach (var pending in obsolete)
        {
            if (pending.Result.TrySetException(new ObjectSceneVersionException())) _ = pending.Result.Task.Exception;
            pending.Cancel();
        }
    }

    public void Clear() => Clear(dispose: false);
    public void Dispose() => Clear(dispose: true);

    private void Clear(bool dispose)
    {
        Pending[] pending;
        lock (_gate)
        {
            _disposed |= dispose;
            _entries.Clear();
            _lru.Clear();
            _bytes = 0;
            pending = _pending.Values.ToArray();
            _pending.Clear();
        }
        foreach (var item in pending)
        {
            item.Cancel();
            item.Result.TrySetCanceled();
        }
    }
}
