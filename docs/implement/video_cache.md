# Video cache: size, read-ahead and eviction

The free space decides how much can be cached, the connection how much needs to
be, and the viewer's position which part. Storage, isolation and the MP4 index
are described in [mp4_index_cache.md](mp4_index_cache.md).

| Part | File |
| --- | --- |
| Limit | `lib/data/sources/video_cache_budget.dart` |
| Storage, eviction, space checks | `lib/data/sources/video_cache_pool.dart` |
| Read-ahead of one playback, metrics | `lib/data/sources/video_cache_session.dart` |
| Targets per source, adjustment | `lib/data/sources/video_read_ahead.dart` |
| Free space of the volume | `lib/data/storage/volume_space.dart` |

## Limit

One limit covers all videos. **Automatic**, the default, is 5 % of the free space
plus what the cache already holds, at most 2 GiB. Automatic and chosen limits
always leave 1 GiB to the system, and less than 32 MiB counts as no cache. A
limit that was saved before Automatic existed was chosen by the user and stays.

The limit is computed at the start, for a new setting, and every 30 seconds while
the cache is in use. Changes below 10 % are ignored, except below 2 GiB of free
space. Every write also checks the real free space; at the reserve the cache
shrinks and stops growing until there is space again. A refused write pauses
writing for 30 seconds. Playback goes on from the source in all these cases. If
the system does not report the free space, the cache does not grow.

## Eviction

1. Blocks without a valid record, at the start.
2. Other videos, least recently used first.
3. The playing video: farthest past first, up to 30 seconds behind the viewer.
4. The playing video: farthest future first, down to the read-ahead window.

The window around the viewer is only given up when the limit itself shrinks. Data
farther ahead never replaces nearer data. Downloads, artwork and history are
outside the pool.

## Read-ahead

The player reports its position through `PlayableStream.playhead` every two
seconds and at once after a jump or pause; desktop player windows forward it to
the main engine, which owns the source. The first report comes two seconds after
opening, or after the jump to the saved position, so reading ahead neither delays
the start of playback nor fetches a beginning that nobody watches.

| Source | Initially | At most |
| --- | --- | --- |
| Local file | – | – |
| LAN: SMB, media servers | 5 s | 15 s |
| LAN: WebDAV, FTP, SFTP | 10 s | 30 s |
| Internet, Relay | 15 s | 60 s |
| Hardly faster than the video | 30 s | 120 s |

Throughput is measured only while a read is under way, smoothed, and compared
with the average bitrate of the file. Three agreeing measurements change the
target: 1–1.5 times the bitrate extends it, more than 3 times returns it to the
initial value, and below 1 it stays bounded, since no buffer makes up for that.
The window takes at most 60 % of the limit, shared by the videos playing.

What the player already holds in memory is not fetched again. Reads of the player
go first, and one that meets a block on its way waits for it instead of
transferring it twice. A long jump, another video or leaving ends the old reads.
Paused, the window is filled once; paused in the background, not at all.

## Sources

SMB uses all of this. A source needs positioned reads and a file version (size
and modification time or similar) to be cached safely. Sources without them, and
media servers, keep the buffer of the player; their targets above apply once they
are connected. Torrent playback is not part of this.

The numbers are first values. `playback_cache_finished` (see `POSTHOG.md`) reports
hits, transferred and unused bytes to tune them.
