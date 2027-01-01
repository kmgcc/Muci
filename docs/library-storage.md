# 资料库存储实现

> [!NOTE]
> 本文说明资料库在磁盘上的样子：目录、数据库结构与数据字典、备份、从旧版本升级，以及开放格式导出。想读取、备份或迁出自己数据的用户，和参与开发的贡献者，都可以从这里开始。两种资料库模式与浏览方式见 [本地音乐资料库](library-system.md)。

一个资料库是一个文件夹。文字信息与它们之间的关系存放在 SQLite 数据库 `Library.sqlite` 中，音频、封面原图与动态封面以普通文件存放。数据库没有加密，任何 SQLite 工具都能读取。

旧版本的资料库由一组 JSON 文件构成，需要先升级才能打开，见 [从旧版本升级](#从旧版本升级)。

## 目录

```text
Muci Library - <资料库名称>/
  Library.sqlite                          # 数据库；使用中另有 -wal 与 -shm
  Media/                                  # 仅托管模式：音频、CUE、WavPack 校正文件
  Artwork/<前两位>/<sha256>.<ext>          # 封面原图
  Motion/<前两位>/<sha256>.<ext>           # 动态封面
  Backups/<时间>.sqlite                    # 数据库备份
  Staging/                                # 写入中的临时文件
  Library.lock                            # 写入锁，防止两个 App 同时写入
  migration-report.json                   # 仅由旧版本升级而来的资料库：升级报告
  Damaged/<时间>/                          # 仅在数据库损坏并从备份恢复后：原来的数据库文件
```

封面与动态封面按内容哈希命名，相同的文件只存一份，写入后不再改动。没有任何引用的文件先等待 24 小时，确认备份也不再需要后才删除。

可以随时重建的数据放在资料库之外，资料库文件夹因此只含需要保留的内容：

| 位置 | 内容 |
| --- | --- |
| `~/Library/Application Support/<App>/Libraries/<资料库 ID>/<实例 ID>/` | 搜索索引 `Search.sqlite` |
| `~/Library/Caches/<App>/Libraries/<实例 ID>/` | 封面派生图、联网结果、主题色等缓存 |
| `~/Library/Application Support/<App>/Global/` | 外部播放的修正，以及库外专辑的动态封面选择；`ExternalPlays.sqlite` 是在其他播放器中听过的歌曲。两者都与具体资料库无关 |

实例 ID 区分同一资料库的不同复制品：复制或恢复出来的资料库会得到新的实例 ID，各自使用自己的索引和缓存。

### 外部播放记录

使用外部播放时，听满两秒的歌曲写入 `ExternalPlays.sqlite`。它独立于所有资料库，不计入资料库的播放次数与历史，清除缓存时保留，也不在资料库的备份与导出之内。可在「设置」的「资料库」页关闭。

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `song` | 播放器里的一首歌，名称以播放器最近一次给出的为准 | `player` 播放器的 Bundle ID；`song_key` 播放器自己的歌曲 ID，没有时由歌名、歌手与时长组成；`title`、`artist`、`album`、`duration_ms`；`attributes` 是播放器给出的其他信息（JSON），例如流派、作曲者、音轨号与年份 |
| `play` | 每次播放 | `played_at`、`ended_at`、`played_ms`（实际听的时长）、`end_position_ms`、`utc_offset_s`；与资料库歌曲匹配时，`library_id` 与 `track_id` 指向它 |

播放器返回的原始数据、封面与歌词不在其中，封面与歌词仍由缓存保存。

## 两种模式

- **托管（`managed`）**：音频复制到 `Media/`，资料库自成一体。
- **原位（`referenced`）**：音频留在原处，数据库记录它属于哪个来源、相对路径是什么、文件身份如何。来源文件夹通过 macOS 安全作用域书签取得读取权限。

模式在创建时确定，写在 `library.mode` 中，数据库会拒绝与模式不符的文件位置。音乐服务器上的歌曲可以加入任一种资料库。

资料库必须放在本机磁盘或直接连接的外置磁盘上。网络位置和云端同步文件夹会破坏 SQLite 的写入保证，App 会拒绝在那里创建或打开。同一时间只有一个 App 能写入一个资料库。

## 读取数据库

App 运行时可以用只读方式打开数据库。请只读取：写入会绕过 App 维护的排序键、关联数据和变更序号。需要修改时使用 App 或 [自动化接口](automation-cli-reference.md)。

```sh
sqlite3 -readonly "$HOME/Music/Muci Library/Library.sqlite" \
  "SELECT title, artist_display, album_title FROM track ORDER BY added_at DESC LIMIT 10;"
```

单独复制 `Library.sqlite` 时，仍在 `-wal` 文件中的修改不会一起带走。需要副本时使用「设置 › 资料库」中的立即备份，或 `muci-automation storage backup`。

约定：

- `application_id` 为 `0x4D554349`（`MUCI`），`user_version` 是结构版本，当前为 2，Muci 2.6.0 为 1。打开较早的版本时，先备份再升级；遇到比自己新的版本会拒绝打开。
- 名为 `*_at` 的时间是 Unix 毫秒，`*_ms` 是毫秒，`mtime_ns` 是纳秒。
- 主键是大写 UUID 文本，封面、歌词与动态封面的主键是内容的 SHA-256。
- `*_sort` 与 `sort_name` 是按资料库排序语言生成的二进制排序键，供排序使用。
- `updated_seq` 是最后一次改动该行的变更序号，对应 `library.change_seq`。

## 数据字典

### 资料库

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `library` | 只有一行，资料库的身份 | `id`；`instance_id` 实例 ID；`display_name`；`mode`；`change_seq` 每次改动加一；`migrated_from` 升级前的资料库 |
| `library_setting` | 随资料库保存的设置 | `key`、`value`，例如 `automaticScanEnabled`、`automaticBackupEnabled`、`referencedTrackDeletePolicy`、`importFilePlacement`（导入时留在原处、复制或移动）、`importFolderSourceID`（接收文件的来源）、`collation.locale`；`preference.day` 是偏好分数最近一次全库重算的日期 |

### 歌曲、专辑与艺人

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `track` | 一首歌曲。各列是当前显示的值 | `title`、`artist_display`、`album_title`、`album_artist_display`；`album_id`；`track_number`、`disc_number`、`year`、`release_date`、`genre`；`duration_ms`；`availability`；`added_at`、`imported_at`；`lyrics_offset_ms`；`media_asset_id` |
| `album` | 专辑 | `canonical_key` 归组键；`display_title`、`artist_display`、`year`；`loudness_unified` 专辑内响度统一，空值为自动判断 |
| `artist` | 艺人 | `canonical_name` 归并键；`display_name`；`disambiguation` 区分同名艺人 |
| `track_artist` | 歌曲的署名 | `role`、`position`、`artist_id`；`credited_name` 是这首歌上写的名字 |
| `metadata_value` | 每个字段的全部已知值及其出处 | `entity_type`（`track`、`album`、`artist`）、`entity_id`、`field`、`value`，加上出处列 |
| `album_track_number` | 联网整理得到的专辑内轨号 | `album_id`、`track_id`、`number` |
| `track_external_id`、`entity_external_id` | 在线服务中的编号 | `provider`（如 `qqmusic`）、`value` |
| `track_stats` | 播放统计 | `play_count`、`complete_play_count`、`skip_count`、`total_played_ms`、`last_played_at`；`like_state` 为 `none`、`liked` 或 `disliked`，`like_changed_at` 是它上次改变的时间；`preference_score` 由 `playback_event` 算出，可以重算；`counted_from` 是重置统计的时间，此前的播放不再计分 |

一首分轨歌曲只占音频文件的一段：`segment_index` 是分轨序号，`segment_start` 与 `segment_length` 除以 `segment_timescale` 得到秒数。

#### 出处列

`metadata_value`、`resource_link` 与 `motion_link` 用同一组列记录每个值从哪里来：

| 列 | 含义 |
| --- | --- |
| `origin` | `user` 用户填写；`user_file` 用户选择的文件；`embedded` 文件内标签；`local_file` 音频旁的文件；`network` 联网结果；`inferred` 由文件名等推断；`generated` App 生成；`legacy` 升级时保留的旧值；`unknown` 出处不明 |
| `selected_by` | `user` 为用户的选择，自动补全和重新扫描都不会替换它；`auto` 为自动选择 |
| `provider`、`provider_item_id`、`source_url` | 联网结果的服务、条目与地址 |
| `confidence`、`match_kind` | 匹配的可信度与方式 |
| `recorded_at` | 记录时间 |

同一字段有多个值时，显示的顺序是：用户的选择、升级保留的旧值、文件内标签、联网结果、推断值。升级保留的旧值可以用 `muci-automation metadata release-retained` 释放。

### 音频文件与来源

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `media_asset` | 一份音频。整轨文件的多首分轨共用一份 | `kind`（`file`、`program`）；`original_file_name`；`format`、`codec`、`bitrate`、`sample_rate`、`bit_depth`、`channels`、`is_lossless`；`byte_size` |
| `media_location` | 音频文件的位置 | 托管：`managed_path`，从 `Media/` 算起；原位：`source_id` 与 `relative_path`，另有 `last_known_path`；服务器：`server_id` 与 `remote_item_id`；`is_primary`；`availability`；`volume_uuid`、`file_id`、`size`、`mtime_ns` 用来认出被移动或改名的文件 |
| `server` | 音乐服务器，每个账号一行，密码保存在钥匙串 | `plugin_id`、`display_name`、`account` |
| `server_route` | 同一服务器在不同网络下的地址 | `position` 小的优先；`url` |
| `media_companion` | 配套文件 | `role` 为 `cue` 或 `wvc` |
| `track_segment_state` | 用户移除的分轨，再次扫描时跳过 | `segment_index` |
| `source` | 原位来源 | `kind`（`directory`、`file`）；`display_name`；`last_known_path`；`monitor_policy`（`off` 为只手动扫描）；`status` |
| `source_excluded_path` | 来源中排除的子文件夹 | `relative_path` |
| `ignore_rule` | 从资料库移除、但文件仍在原处的歌曲，扫描时跳过 | 文件身份与 `last_known_path` |
| `conversion_record` | NCM 文件与转换结果的对应关系 | `source_path`、`output_media_asset_id`、`state` |

`availability` 的取值为 `available`、`missing`（文件不在）、`volumeUnavailable`（磁盘未连接）、`permissionDenied`（没有读取权限）。文件不在时歌曲仍保留，放回原处即可恢复。

### 播放列表与排序

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `playlist` | 播放列表 | `name`、`description`；`artwork_mode` 为 `custom`、`generated` 或 `none`；`updated_at` 是名称、说明、自选封面或歌曲上次改变的时间，升级前未改过的列表为空 |
| `playlist_entry` | 列表中的歌曲，同一首可以出现多次 | `id`；`position`；`added_at`；`manual` 为 1 时由用户加入 |
| `playlist_source_binding` | 播放列表跟随的来源 | `source_id`；`relative_path` 是来源中的子文件夹，空值为整个来源 |
| `playlist_entry_source` | 歌曲因哪一项跟随关系而在列表中 | `binding_id` |
| `binding_exclusion`、`playlist_exclusion` | 用户从跟随的列表中移除的歌曲，之后的扫描不再加回 | `track_id` |
| `collection_order` | 各列表的排序方式 | `scope_type`（`allSongs`、`allAlbums`、`allArtists`、`allPlaylists`、`playlist`、`album`、`artist`）、`sort_key`、`sort_order` |
| `collection_custom_position` | 专辑、艺人与各总览的手动排列顺序，歌单的顺序在 `playlist_entry.position` | `item_id`、`position`；按自定义降序排列时，`position` 最大的在最前 |

解除跟随时，只因这项跟随关系而在列表中的歌曲默认随之离开列表，也可以选择保留；歌曲始终留在资料库中。只有明确选择的文件夹才会成为播放列表的跟随来源，单独挑选的文件只加入列表。

### 封面、歌词与动态封面

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `resource` | 一份封面或歌词 | `hash`；`kind`（`image`、`lyrics`）；`storage` 为 `file` 时在 `Artwork/`，为 `inline` 时在 `resource_data`；`ext`、`width`、`height` |
| `resource_data` | 歌词文本 | `data` |
| `resource_link` | 谁在使用它 | `owner_type`、`owner_id`；`role` 为 `artwork`、`playlist.custom`、`playlist.generated`、`lyrics.ttml`、`lyrics.lrc` 或 `lyrics.text`；加上出处列。`resource_hash` 为空表示用户选择不使用 |
| `resource_variant`、`artwork_color` | 缩略图与主题色，可重建 | `variant`、`colors` |
| `motion_artwork` | 一份动态封面，文件在 `Motion/` | `hash`、`ext`、`width`、`height`、`duration_ms` |
| `motion_link` | 歌曲或专辑使用的动态封面 | `variant`（`square`、`tall`）；`loop_start_ms`、`loop_duration_ms`；加上出处列 |

### 播放记录与分析

| 表 | 内容 | 主要列 |
| --- | --- | --- |
| `playback_event` | 每次播放，数量没有上限 | `played_at`、`played_ms`、`duration_ms`；`outcome` 为 `completed`、`skipped`、`interrupted` 或 `too_short`（不足两秒，不计播放次数）；`start_reason`、`end_reason`、`order_mode`、`placement`、`queue_source` 记录播放如何开始、结束、来自哪里；`ended_at`、`end_position_ms`、`furthest_ms`、`seeked`、`utc_offset_s`；`server_id` 与 `remote_item_id` 是实际听到的服务器歌曲，播放本机文件时为空；升级前的记录在新增字段上为空；`title`、`artist`、`album` 保留当时的名称，歌曲删除后记录仍可读 |
| `audio_analysis` | 响度等分析结果，可重新计算 | `kind`、`algorithm_version`、`values` |
| `motion_alignment` | 动态封面与音频的对齐 | `offset_ms`、`matched` |
| `enrichment_record` | 联网查询的完整结果 | `payload`（JSON） |

### 运行状态

这些表服务于 App 自身，内容会被定期清理：`background_job` 与 `background_job_item`（任务与逐项结果）、`pending_file_operation`（写到一半的文件操作，下次打开时补完或撤销）、`change_tombstone`（供搜索索引跟进的删除记录）、`migration_state` 与 `migration_source_item`（升级过程；启用后只保留 `phase` 与升级报告 `report`）。

## 写入与变更

所有修改经由 `MuciLibraryStore` 包中的命令执行。一个命令是一个事务：要么全部写入，要么什么都没有改变，随后发布一份变更说明，界面、播放队列与搜索索引只更新受影响的部分。

涉及文件的操作先把意图记入 `pending_file_operation`，再移动文件、提交数据库。App 中途退出后，下次打开会按记录补完或撤销。

导入按批读取与提交，占用的内存与文件总数无关。取消导入时，已经提交的歌曲保留，正在写入的一批会写完。

## 来源与扫描

App 通过 FSEvents 得知来源中的变化，只读取变化过的文件夹；关闭期间的变化在下次打开时补看。文件按卷、文件编号、大小与修改时间识别，因此移动或改名后仍是同一首歌，歌曲信息、统计与播放列表都会保留。「自动扫描资料库」可以按库关闭，之后由用户手动扫描。

原位歌曲的删除有两种方式：

- **仅从资料库移除**：文件留在原处并记入 `ignore_rule`，扫描不会把它加回；文件离开原处后再放回，或手动重新导入，都会解除这条记录。
- **将原文件移到废纸篓**：先移动文件，失败时歌曲保留。

移除来源会移除只属于它的歌曲，外部文件不受影响。

NCM 文件转换后的音频写在来源文件夹中并使用新文件名，原文件保持不变。视频容器（MP4、M4V、MOV）导入时提取音轨，画面用作封面与动态封面，原视频保持不变。

## 备份与恢复

备份是数据库的完整副本，保存在 `Backups/`，写入后会校验。它包含歌曲信息、播放列表、统计、播放记录与歌词；封面与动态封面的文件在备份保留期内不会被清理。**备份不含音频**，托管资料库的音频请另行备份整个文件夹。

- **自动备份**：资料库有改动时每天最多一次，在空闲时进行；满两天没有备份时不再等待空闲。磁盘空间不足时跳过，并在设置中提示。默认开启，可按库关闭。
- **强制备份**：恢复备份之前，以及升级数据库结构之前。
- **保留**：最近的 5 份，更早的每周留 1 份，最多 4 份。每天备份时可以回到大约一个月前。总大小不超过数据库的 10 倍，超出时先删较早的，至少留下 1 份。手动备份与恢复前的备份同样计入。

恢复会先为当前状态再做一份备份，然后用所选备份替换数据库内容。备份之后才加入 `Media/` 的音频不会被删除，可以重新导入。

## 从旧版本升级

2.5.x 及更早的资料库是一组 JSON 文件。升级会在旧资料库旁边新建一个数据库格式的资料库，旧资料库只被读取，内容保持原样。

- **范围**：2.3.4 及之后的资料库可以直接升级。更早的资料库没有 `library.json`，先用 Muci 2.5.1 打开一次，再回来升级。由更新版本写成的资料库会被拒绝。
- **带过去的内容**：歌曲信息、播放列表与顺序、封面、歌词、动态封面、统计与播放记录。资料库 ID 保持不变，出处无法判断的旧值记为 `legacy`，见 [出处列](#出处列)。
- **空间**：新旧资料库在同一个 APFS 磁盘时，音频与封面以克隆方式带过去，几乎不多占空间；其他情况会完整复制一份。
- **位置**：新资料库需要放在本机磁盘或直接连接的外置磁盘上。来源文件夹所在的磁盘没有连接时，升级照常进行，连接后再扫描。
- **中断与核对**：升级可以取消，也可以在中断后继续。App 会逐项核对新资料库，全部一致才启用；核对不通过时继续保留旧资料库。
- **完成之后**：升级报告 `migration-report.json` 列出没有带过去的文件。确认新资料库无误后，可以把旧资料库移到废纸篓。在那之前，旧版本的 Muci 仍能打开它，两边此后的改动互不同步。

Apple Music 类型的资料库没有自己的音频，不参与升级，歌曲仍在「音乐」App 中。

## 开放格式导出

`library bundle-export` 把整个资料库写成一个普通文件夹，不依赖 Muci 就能读取：

```sh
muci-automation library bundle-export --dry-run --json
muci-automation library bundle-export --confirm --json
```

```text
library.json
tracks.jsonl
albums.jsonl
artists.jsonl
playlists.json
history.jsonl
resources/<hash>.<ext>      # 封面与歌词
motion/<hash>.<ext>         # 动态封面
audio/<音频 ID>.<ext>        # includeAudio 为 false 时没有
```

`.jsonl` 每行是一个 JSON 对象。时间为 ISO 8601，时长与偏移以秒计，没有值的字段会省略。文件引用一律是从导出文件夹算起的路径。导出先写入隐藏的临时文件夹，完整后才改为正式名称。

| 文件 | 内容 |
| --- | --- |
| `library.json` | `format` 为 `muci-library`，`version` 为格式版本（当前 1）；`id`、`name`、`mode`、`exportedAt`、`includesAudio`；`sources` 列出来源的 `id`、`name`、`kind` |
| `tracks.jsonl` | `id`、`title`、`artist`、`album`、`albumID`、`albumArtist`、`trackNumber`、`discNumber`、`releaseDate`、`genreTags`、`language`、`labelOrCompany`、`description`、`duration`、`addedAt`、`importedAt`、`importedFrom`（复制进资料库的歌曲原来的位置）、`lyricsOffset`、`qqMusicSongMid`、`musicBrainzReleaseID`、`availability`、`playlistIDs`，以及下表各项 |
| `albums.jsonl` | `id`、`title`、`artist`、`year`、`releaseDate`、`type`、`description`、`genreTags`、`language`、`labelOrCompany`、`qqMusicAlbumMid`、`artwork`、`loudnessUnified` |
| `artists.jsonl` | `id`、`name`、`canonicalName`、`foreignName`、`region`、`description`、`genreTags`、`qqMusicSingerMid`、`artwork` |
| `playlists.json` | 数组，每项有 `id`、`name`、`description`、`createdAt`、`updatedAt`、`artwork` 与按顺序排列的 `trackIDs` |
| `history.jsonl` | `id`、`trackID`、`playedAt`、`playedSeconds`、`duration`、`title`、`artist`、`album`、`outcome`、`startReason`、`endReason`、`orderMode`、`placement`、`queueSource`、`endedAt`、`endPosition`、`furthestPosition`、`seeked`、`utcOffsetSeconds`、`serverID`、`serverItemID`；含不足两秒的播放（`outcome` 为 `too_short`） |

`tracks.jsonl` 中的嵌套对象：

| 字段 | 内容 |
| --- | --- |
| `audio` | `id`、`fileName`、`format`、`codec`、`bitrateKbps`、`sampleRate`、`bitDepth`、`channels`、`isLossless`、`bytes`；`file` 是导出的音频，没有导出时省略 |
| `segment` | 分轨歌曲在音频中的位置：`index`、`start`、`duration`、`area` |
| `locations` | 音频在资料库中的位置：`path`、`sourceID` |
| `credits` | `artistID`、`name`、`role` |
| `artwork`、`lyrics`、`motion` | 封面路径；歌词的 `format`、`file`、`source`；动态封面的 `variant`、`file`、`loopStart`、`loopDuration` |
| `stats` | `like`、`playCount`、`completePlayCount`、`skipCount`、`quickSkipCount`、`playedSeconds`、`lastPlayedAt`、`lastCompletedAt`、`lastSkippedAt`、`likeChangedAt` |
| `values` | 每个字段的全部已知值：`field`、`value`、`origin`、`provider`、`chosenByUser` |

只需要部分歌曲的文件时使用 `files export`，可以选择音频、歌词、封面与动态封面。

## 缓存与清理

「设置 › 存储与维护 › 存储空间」按类别列出占用，并分别给出文件大小与实际占用的磁盘空间：APFS 克隆的文件共用同一份数据，删除其中一份未必能腾出空间。

| 类别 | 清理方式 |
| --- | --- |
| 音频、资料库内容、备份、App 数据 | 只有明确的删除操作才会移除 |
| 搜索索引 | 单独重建 |
| 封面缓存、联网结果、其他缓存 | 可以随时清理 |

`LibraryCacheArea` 登记每个缓存目录的路径、类别、大小上限和清理方式，新增缓存只需登记一处。判断一份数据属于哪一类时，先看它能否完整重建，再看其中有没有用户的选择：

```text
数据能否完整重建？
  ├─ 否 → 用户数据，不进入缓存清理
  └─ 是 → 是否包含用户手动选择？
           ├─ 是 → 单独的重置操作
           └─ 否 → 登记为缓存
```

外部播放的自动匹配结果属于缓存；用户的手动匹配、手动歌词与手动封面属于用户数据，存放在全局位置，切换资料库后仍然有效。

切歌时，播放界面保留旧封面，新封面准备好后再替换，只有确认没有封面或加载失败后才显示占位图。

搜索索引的结构与算法见 [曲库搜索](search.md)。
