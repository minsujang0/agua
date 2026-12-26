# Agua 설정

이 문서는 `Sources/SettingsSpec.swift`에서 빌드할 때 만들어집니다. 직접 고치지 말고 그 파일을 고치세요.

읽기·바꾸기는 `aguactl`로 합니다. 예: `aguactl get altTabModifier`, `aguactl set barTheme pill`, `aguactl reset barTheme`.

## 바

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `barTheme` | string: `classic` 클래식, `pill` 알약 | classic | 모양 · **테마** — 클래식은 화면 아래 전체 폭 바, 알약은 앱 알약과 트레이 알약이 떠 있는 바입니다. |
| `barScale` | number: `0.86` 작게, `1.0` 보통, `1.14` 크게, `1.29` 아주 크게 | 1.0 | 모양 · **알약 크기** — 알약 테마에서만 씁니다. 보통이 높이 56pt입니다. |
| `barHideInFullscreen` | bool | true | 동작 · **전체화면에서 숨기기** — 앱이 화면을 통째로 덮으면 그 화면의 바를 감춥니다. 커서를 화면 맨 아래 끝에 대면 잠깐 올라옵니다. |
| `glassStyle` | integer: `0` 또렷하게, `1` 투명하게 | 1 | 모양 · **패널 글래스** — 시작 메뉴·미리보기·미디어 카드 같은 패널의 유리 종류입니다. |
| `glassFrost` | number: `0.0` 없음, `0.6` 살짝, `1.0` 흐릿하게 | 1.0 | 모양 · **투명 글래스 밑 흐림** — 투명 글래스일 때 뒤 글씨가 비쳐 읽기 어렵지 않게 젖빛 블러를 깝니다. |
| `centeredLayout` | bool | false | 배치 · **아이콘 가운데 정렬** — Windows 11처럼 앱 아이콘을 가운데로 모읍니다. |
| `fitWindowsAboveBar` | bool | true | 배치 · **창이 바를 덮지 않게 맞추기** — 창 아래 끝을 바 윗선에 맞춥니다. |
| `notifCollect` | bool | true | 칩 · **알림 모아보기** — macOS 알림 기록을 읽어 고른 앱의 알림을 트레이 왼쪽 칩과 패널에 앱별로 모아 본문 전체를 보여 줍니다. 전체 디스크 접근 권한이 필요합니다. 오른쪽 위 배너를 없애려면 시스템 설정 → 알림에서 그 앱의 배너 스타일을 '없음'으로 두세요. |
| `notifApps` | stringList | [] | 칩 · **모아 볼 앱** — 비워 두면 모든 앱의 알림을 모읍니다. |
| `notifSummarize` | bool | true | 칩 · **알림 AI 요약** — 안 읽은 알림을 채널별로 로컬 codex CLI에 보내 한두 문장 요약과 '직접 손대야 할 메시지 수'를 받습니다. 칩의 주황 배지와 패널 맨 앞 카드에 나옵니다. 알림 본문이 codex(ChatGPT 계정)로 나갑니다. |
| `notifOpenViaNC` | bool | true | 칩 · **알림 센터의 원래 알림으로 열기** — 알림을 누르면 알림 센터에 남아 있는 원래 알림을 대신 눌러, 앱이 원래 가던 곳(채팅방·스레드)으로 엽니다. 알림 센터에서 지워진 알림은 딥링크로 엽니다. |
| `notifSyncNC` | bool | true | 칩 · **알림 센터와 읽음 맞추기** — Agua에서 치우거나 읽음으로 한 알림(원래 앱에서 그 대화를 봐서 읽음이 된 것 포함)을 macOS 알림 센터에서도 닫습니다. |
| `notifSummaryModel` | string | gpt-6.2-sol | 칩 · **요약 모델** — codex exec -m 에 넘길 모델입니다. reasoning은 low로 고정합니다. 비우면 gpt-6.2-sol. |
| `chipAgentStatus` | bool | true | 칩 · **에이전트 진행·결정 칩** — 에이전트가 aguactl status로 보낸 진행 상황과 aguactl ask로 보낸 결정 요청을 트레이에 칩으로 띄웁니다. 누르면 결정함이 열립니다. |
| `chipMeeting` | bool | true | 칩 · **회의 카운트다운** — 화상 회의 링크나 참석자가 있는 일정이 곧 시작하면 트레이에 남은 시간을 띄우고, 회의 중에는 결정 요청 알림을 모아 뒀다가 끝나면 알립니다. 캘린더 권한이 필요합니다. |
| `chipMeetingLeadMinutes` | number (1.0…60.0) | 10.0 | 칩 · **회의 몇 분 전부터** — 회의 칩이 뜨기 시작하는 시점입니다. |
| `chipMeetingPauseMusic` | bool | true | 칩 · **회의 칩으로 들어가면 음악 멈춤** — 회의 칩을 눌러 회의에 들어갈 때 재생 중인 음악을 일시정지합니다. |

## 앱 표시

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `hideAppsWithoutWindows` | bool | true | 보일 앱 · **창 없는 앱 숨기기** — 창이 하나도 없는 실행 중인 앱을 바에서 뺍니다. 고정 앱과 아래 '항상 표시' 앱은 예외입니다. |
| `appsPerScreen` | bool | false | 보일 앱 · **화면마다 그 화면의 앱만** — 모니터가 여러 대일 때 켜진 앱은 창이 있는 화면의 바에만 보입니다. 실행 안 한 고정 앱은 모든 바에 보입니다. |
| `pinnedEntries` | stringList | /System/Library/CoreServices/Finder.app | **고정 항목** — 바에 고정한 앱의 .app 경로와 구분선(divider:<uuid>)을 순서대로 적습니다. 보통은 바에서 끌어서 다룹니다. |
| `alwaysShowApps` | stringList | [] | **항상 보일 앱** — 창이 없어도 바에 남길 앱의 .app 경로 목록입니다. |
| `stashApps` | stringList | [] | **미디어 상자** — 바 오른쪽 미디어 상자에 넣을 앱입니다. 누르면 위로 격자가 열립니다. 바에서 앱을 끌어다 넣고, 우클릭으로 넣고 뺄 수도 있습니다. |
| `tuckShown` | bool | true | **접는 칸 손잡이** — 앱 줄 오른쪽 끝에 손잡이를 둡니다. 누르면 접어 둔 앱이 옆으로 펼쳐집니다. 넣어 둔 앱이 있으면 꺼도 보입니다. |
| `tuckedApps` | stringList | [] | **접는 칸** — 앱 줄에서 접어 둘, 잘 안 쓰는 앱입니다. 바에서 앱을 손잡이로 끌어다 넣고, 우클릭으로 넣고 뺄 수도 있습니다. |

## 창 미리보기

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `thumbnailsEnabled` | bool | true | **아이콘에 올리면 창 썸네일** — 바 아이콘에 마우스를 올리면 그 앱의 창 썸네일을 보여 줍니다. 화면 기록 권한이 필요합니다. |
| `hoverDelay` | number (0.05…1.2) | 0.35 | **뜨기까지 지연** — 아이콘에 마우스를 올린 뒤 미리보기가 뜨기까지 기다리는 시간입니다. |

## 창 전환

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `altTabEnabled` | bool | true | 단축키 · **알트탭으로 창 전환** — 수정키+Tab을 누르고 있는 동안 창을 늘어놓고, 손을 떼면 고른 창으로 갑니다. 손쉬운 사용 권한이 필요합니다. |
| `waitCycleEnabled` | bool | true | 단축키 · **⌥Esc로 대기 세션 순회** — 누를 때마다 입력을 기다리는 AI 세션을 하나씩 엽니다. 다 돌면 처음 보던 창으로 돌아오고, ⌥⇧Esc는 바로 돌아갑니다. |
| `waitCycleIncludeScanned` | bool | false | 단축키 · **예약 작업 세션도 순회** — 끄면 직접 연 세션만 돕니다. 켜면 예약 작업([매일] …)처럼 기록에만 남은 대기 세션도 돕니다. |
| `altTabModifier` | string: `option` ⌥ Option, `command` ⌘ Command | option | 단축키 · **수정키** — ⌘을 고르면 macOS 기본 앱 전환기(⌘Tab)를 대신합니다. |
| `altTabSameAppKey` | bool | true | 단축키 · **수정키+`로 같은 앱 창끼리 돌기** — 지금 앞에 있는 앱의 창끼리만 돕니다. |
| `altTabLayout` | string: `grid` 격자, `list` 목록 | grid | 보기 · **보기** — 격자는 카드, 목록은 아이콘·제목 한 줄씩(번호 1~9로 바로 이동)입니다. |
| `altTabThumbnails` | bool | true | 보기 · **창 썸네일** — 끄면 큰 아이콘 타일만 보여 줍니다(화면 기록 권한 불필요). |
| `altTabListPreview` | bool | true | 보기 · **목록 옆 미리보기** — 목록 보기에서 고른 창의 모습을 오른쪽 카드에 크게 보여 줍니다(화면 기록 권한 필요). |
| `altTabThumbnailSize` | string: `small` 작게, `medium` 보통, `large` 크게 | medium | 보기 · **썸네일 크기** — 격자 보기 카드 크기입니다. |
| `altTabUnit` | string: `windows` 창, `apps` 앱 | windows | 보기 · **한 칸 단위** — 창마다 한 칸, 또는 앱마다 한 칸(가장 앞 창으로 이동, 창 개수 표시)입니다. |
| `altTabScope` | string: `all` 모든 화면, `screen` 현재 화면 | all | 넣을 창 · **보일 창** — 모든 화면의 창, 또는 마우스가 있는 화면의 창만 보여 줍니다. |
| `altTabIncludeMinimized` | bool | true | 넣을 창 · **최소화된 창** — 목록 끝에 넣습니다. |
| `altTabIncludeHidden` | bool | true | 넣을 창 · **가린(⌘H) 앱의 창** — 고르면 그 앱을 다시 보이게 합니다. |
| `altTabIncludeWindowlessApps` | bool | false | 넣을 창 · **창 없는 앱** — 실행 중이지만 창이 없는 앱도 끝에 넣고, 고르면 새 창을 엽니다. |
| `altTabExcludeApps` | stringList | [] | 넣을 창 · **뺄 앱** — 전환기에 넣지 않을 앱입니다. |
| `altTabMouse` | string: `hover` 올리면 고르기, `click` 누르면 이동, `off` 안 씀 | hover | 동작 · **마우스** — 올리면: 커서를 움직여 올린 항목을 고릅니다(뜰 때 커서 밑 항목은 무시). 누르면: 눌러야 고르고 이동합니다. |
| `altTabScreen` | string: `mouse` 마우스 화면, `active` 앞 창 화면, `main` 주 화면 | mouse | 동작 · **띄울 화면** — 전환기 패널을 어느 모니터 가운데에 띄울지입니다. 떠 있는 동안에는 옮겨 다니지 않습니다. |
| `altTabShowDelay` | number (0.0…0.6) | 0.13 | 동작 · **표시 지연** — 이 시간 안에 손을 떼면 패널 없이 바로 직전 창으로 갑니다. |

## 시작 메뉴

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `startRepoRoots` | stringList | ~/Developer | 찾을 곳 · **레포 폴더** — 이 폴더 아래(두 단계까지)의 git 레포를 '레포' 칸에 보여 줍니다. |
| `startFileRoots` | stringList | ~/Downloads, ~/Desktop, ~/Documents | 찾을 곳 · **파일 폴더** — 최근 파일과 파일 검색에 쓰는 폴더입니다(다섯 단계까지). |
| `startLinearWorkspace` | string |  | 다른 곳에서 찾기 · **Linear 워크스페이스** — 'Linear 검색'이 여는 linear.app/<이름>입니다. |
| `startPinned` | stringList | [] | **시작 메뉴 고정 앱** — '고정됨'에 보일 .app 경로입니다. 비우면 바 고정 앱을 씁니다. 보통은 시작 메뉴에서 우클릭으로 다룹니다. |

## 음악

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `musicTrayInfo` | bool | true | 트레이 · **트레이에 곡 정보** — 끄면 이전·재생·다음 버튼만 둡니다. |
| `musicTrayCompact` | bool | true | 트레이 · **자리 없으면 트레이 미디어 접기** — 화면마다 따로 판단합니다. 앱 알약과 겹칠 만큼 좁은 화면에서만 앨범아트와 재생 버튼만 두고, 마우스를 올리면 곡 정보와 이전·다음 버튼을 펼칩니다. |
| `musicWave` | bool | true | 트레이 · **바 배경에 앨범아트 흐르기** — 곡이 있으면 트레이 알약 배경에 앨범아트를 늘여 천천히 움직이게 합니다. |
| `musicArtSpread` | number (0.3…1.0) | 0.85 | 트레이 · **앨범아트 번짐 길이** — 트레이 알약 너비에서 앨범아트가 번지는 비율입니다. |
| `musicArtFade` | bool | true | 트레이 · **곡 바뀔 때 부드럽게** — 곡이 바뀌면 앨범아트를 페이드로 바꿉니다. |
| `mediaCardBackdrop` | bool | true | 미디어 카드 · **앨범아트 배경** — 미디어 카드에 흐린 앨범아트를 깔아 곡 색을 띠게 합니다. |
| `mediaCardVolume` | bool | true | 미디어 카드 · **볼륨 줄** — 미디어 카드 아래에 시스템 볼륨 슬라이더를 둡니다. |

## 위젯

| 키 | 형식 | 기본값 | 설명 |
|---|---|---|---|
| `disabledWidgets` | stringList | [] | **끈 위젯** — 끈 위젯 id 목록입니다. 기본 위젯은 sessions, music, actions, 스크립트 위젯은 파일 이름입니다. |
| `actionsFromMenus` | bool | true | **메뉴에서 '새 …' 액션 자동 수집** — 실행 중인 앱의 파일 메뉴에서 '새 …' 항목을 앱 액션으로 가져옵니다. |

