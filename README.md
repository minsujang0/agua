# Agua

macOS 화면 아래에 띄우는 작업 표시줄입니다. Dock 대신 쓰는 앱 바, 알림을 AI로 묶어 주는 알림 패널, 시작 메뉴를 한 앱에 담았습니다.

*A Windows‑style taskbar for macOS: per‑window app bar, AI‑summarized notification inbox, and a start menu. Swift/SwiftUI, no Xcode project.*

![바](docs/images/bar.png)

## 무엇을 하나

**앱 바**
- 실행 중인 앱과 고정한 앱을 보여 주고, 아이콘 아래 점으로 창 개수를 표시합니다(앞에 있는 앱은 강조색).
- 아이콘에 마우스를 올리면 창 썸네일이 뜨고, 창이 여러 개면 골라서 그 창 하나만 앞으로 올립니다.
- 모니터마다 바가 따로 뜨고, 자리가 모자라면 오른쪽 트레이의 미디어 위젯이 접힙니다.
- ⌥Tab 창 전환기, 지금 재생 중인 음악·영상 컨트롤, 배터리·시계.

**알림 패널** — macOS 알림 기록을 읽어 채널(대화방·채널·이슈)별로 묶습니다.

![알림 패널](docs/images/notifications.png)

- 채널마다 로컬 [Codex CLI](https://github.com/openai/codex)로 한두 문장 요약과 '내가 손대야 할 메시지 수(주의)'를 붙입니다(선택).
- 카드를 누르면 알림 센터의 원래 알림을 대신 눌러 앱이 원래 가려던 곳(그 대화, 그 스레드)으로 갑니다. 못 찾으면 알림 안의 딥링크로 엽니다.
- 오른쪽으로 밀어서 치우기, 우클릭으로 앱·채널 음소거(1시간·오늘·계속).
- 내가 알림을 어떻게 다루는지(열기·펼치기·치우기·음소거)로 채널마다 '열어 볼 확률'을 배워, 패널 순서와 주의 개수를 조정합니다.
- 원래 앱에서 그 대화를 보고 있으면(앞 창 제목으로 판단) Agua에서도 읽음으로 바뀝니다.

**시작 메뉴**

![시작 메뉴](docs/images/start-menu.png)

- 고정 앱(창 개수 점 포함), 추천(최근 앱·에이전트 세션), 레포, 최근 파일, 오늘 일정과 회의 참가 버튼.
- 앱·레포·파일·시스템 설정 검색, 계산기, Claude·웹·Linear로 넘기기. 밝기·방해 금지·볼륨.

**에이전트 세션** — Claude Code·Codex 세션이 작업 중인지, 입력을 기다리는지 바에 띄우고 ⌥Esc로 대기 중인 세션을 차례로 엽니다.

## 설치

필요한 것: macOS 14 이상(Apple Silicon), Xcode 또는 Command Line Tools(`swiftc`).

```bash
git clone https://github.com/minsujang0/agua.git
cd agua
./build.sh
```

`build.sh`가 `~/Applications/Agua.app`을 만들고 `aguactl`을 `~/.local/bin`에 연결합니다. 앱이 켜져 있으면 끄고 다시 설치하므로, 끝나면 `open ~/Applications/Agua.app`으로 켭니다.

번들 ID는 기본이 `local.agua.Agua`입니다. 바꾸려면 저장소 루트에 `build.local`을 만들어 `BUNDLE_ID=...`를 적습니다(git에 올라가지 않습니다). 번들 ID를 바꾸면 아래 권한을 다시 줘야 합니다.

### 권한

| 권한 | 쓰는 곳 |
|---|---|
| 손쉬운 사용 | 창 목록·창 올리기, 알림 센터 항목 누르기 |
| 화면 기록 | 창 썸네일 |
| 전체 디스크 접근 | 알림 기록 읽기(`~/Library/Group Containers/group.com.apple.usernoted`) |
| 캘린더 | 시작 메뉴의 오늘 일정 |

키체인에 코드 서명 인증서가 있으면 그걸로 서명합니다. ad‑hoc 서명은 빌드마다 바뀌어 권한이 풀립니다.

## 설정과 CLI

설정은 앱의 설정 창이나 `aguactl`로 바꿉니다. 모든 키는 [docs/SETTINGS.md](docs/SETTINGS.md)에 있습니다.

```bash
aguactl list                          # 설정 전체
aguactl set barScale 1.1              # 값 바꾸기
aguactl notifs                        # 알림 채널·요약·학습 점수(JSON)
aguactl start                         # 시작 메뉴 열기
```

## 개인정보

- 알림은 이 맥 안에서만 읽습니다. 요약을 켜면 안 읽은 알림 본문이 로컬 `codex exec`를 거쳐 그 CLI가 쓰는 모델로 갑니다. 끄려면 `aguactl set notifSummarize false`.
- 읽음·학습 기록은 `UserDefaults`와 `~/Library/Application Support/AppBar/`에만 남습니다.

## 알아 둘 것

- 비공개 API를 씁니다: `_AXUIElementGetWindow`(AX 창 → 창 ID), SkyLight 창 올리기, MediaRemote(지금 재생). macOS가 바뀌면 깨질 수 있습니다.
- 알림 DB 구조와 알림 센터 접근성 트리는 문서화되지 않은 것이라 macOS 27에서 확인했습니다.
- UI 문구는 한국어입니다.

## 라이선스

MIT
