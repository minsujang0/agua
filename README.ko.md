<p align="center">
  <img src="docs/images/logo.png" width="128" alt="Agua 아이콘">
</p>

<h1 align="center">Agua</h1>

<p align="center">
  macOS용 작업 표시줄입니다. 창 단위 앱 바, AI로 묶어 주는 알림함, 시작 메뉴, 에이전트 세션 칩을 한 앱에 담았습니다.
</p>

<p align="center">
  <a href="README.md">English</a> · <b>한국어</b>
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-000?logo=apple">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue">
</p>

![Agua 바](docs/images/bar.png)

Agua는 Dock 대신 화면 아래에 바를 띄웁니다. Xcode 프로젝트 없이 `swiftc`로 빌드하는 Swift/SwiftUI 앱 하나입니다.

> [!NOTE]
> 스크린샷은 모두 가짜 데이터로 찍었습니다.

## 기능

### 앱 바
- 실행 중인 앱과 고정한 앱을 보여 주고, 아이콘 아래 점으로 열린 창 개수를 표시합니다(앞에 있는 앱은 강조색).
- 아이콘에 마우스를 올리면 창 썸네일이 뜨고, 하나를 고르면 그 창만 앞으로 올라옵니다.
- 모니터마다 바가 따로 뜹니다. 자리가 모자라면 트레이의 미디어 위젯부터 접힙니다.
- 알림 모아보기를 오른쪽 아래에 별도 창으로 고정할 수 있고, 채널마다 한 줄씩 보이는 얇은 모드도 있습니다.
- **미디어 상자**: 음악·시계 옆에 있는 버튼입니다. 누르면 위로 격자가 열려 넣어 둔 앱이 보입니다(앱을 끌어다 놓거나 우클릭 → 미디어 상자에 넣기).
- **접는 칸**: 앱 줄 오른쪽 끝의 `‹` 손잡이입니다. 누르면 잘 안 쓰는 앱이 옆으로 펼쳐지고, 마우스가 떠나면 다시 접힙니다(앱을 손잡이로 끌어다 놓거나 우클릭 → 접는 칸에 넣기).
- ⌥Tab 창 전환기와 지금 재생 중 컨트롤. 배터리를 누르면 성능·충전 횟수·소비 전력을, 시계를 누르면 달력과 오늘 일정을 보여 줍니다.

### 에이전트 세션
![에이전트 칩](docs/images/agent-chip.png)

- Claude Code·Codex 세션 중 작업 중인 것과 내 입력을 기다리는 것을, 그 세션을 띄운 앱 아이콘에 배지로 표시합니다.
- 시작 버튼 옆 칩이 방금 끝난 세션을 차례로 보여 줍니다. ⌥Esc를 누르면 기다리는 다음 세션이 열립니다.
- 스크립트도 칩을 띄울 수 있습니다. 진행 칩은 `aguactl status`, 버튼 달린 질문은 `aguactl ask`이고, 질문은 누른 답을 돌려줍니다.

### 알림함
![알림함](docs/images/notifications.png)

macOS 알림 기록을 읽어 대화 단위(Slack 채널, 채팅방, 이슈, 메일 스레드)로 묶습니다.

- 묶음마다 로컬 [Codex CLI](https://github.com/openai/codex)로 한 줄 요약과 '내가 손대야 할 메시지 수(주의)'를 붙입니다(선택).
- 카드를 누르면 알림 센터의 원래 알림을 대신 눌러서, 앱이 원래 가려던 곳이 그대로 열립니다. 실패하면 알림 안의 딥링크로 엽니다.
- 카드를 옆으로 밀면 치워지고, 우클릭으로 앱·채널을 1시간·오늘·계속 음소거할 수 있습니다.
- 열기·펼치기·치우기·음소거 기록으로 채널마다 '열어 볼 확률'을 배워서, 패널 순서와 주의 개수를 조정합니다.
- 원래 앱에서 그 대화를 읽으면(앞 창 제목으로 판단) Agua에서도 읽음으로 바뀝니다.

### 시작 메뉴
![시작 메뉴](docs/images/start-menu.png)

- 고정 앱(창 개수 점 포함), 추천(최근 앱·에이전트 세션), 레포, 최근 파일, 오늘 일정과 회의 참가 버튼.
- 앱·레포·파일·시스템 설정 검색, 계산기, 검색어를 Claude·웹·Linear로 넘기기. 밝기·방해 금지·볼륨.

## 설치

macOS 14 이상(Apple Silicon)과 Xcode 또는 Command Line Tools(`swiftc`)가 필요합니다.

```bash
git clone https://github.com/minsujang0/agua.git
cd agua
./build.sh
open ~/Applications/Agua.app
```

`build.sh`는 `~/Applications/Agua.app`을 만들고 `aguactl`을 `~/.local/bin`에 연결합니다. 켜져 있던 Agua는 끄고 설치하며, 다시 켜 주지는 않습니다.

번들 ID 기본값은 `local.agua.Agua`입니다. 바꾸려면 저장소 루트에 `build.local`을 만들고 `BUNDLE_ID=...`를 적습니다(git에 올라가지 않습니다). 번들 ID를 바꾸면 아래 권한을 다시 줘야 합니다.

### 권한

| 권한 | 쓰는 곳 |
|---|---|
| 손쉬운 사용 | 창 목록·창 올리기, 알림 센터 항목 누르기 |
| 화면 기록 | 창 썸네일 |
| 전체 디스크 접근 | 알림 기록 읽기(`~/Library/Group Containers/group.com.apple.usernoted`) |
| 캘린더 | 시작 메뉴의 오늘 일정 |

키체인에 코드 서명 인증서가 있으면 그걸로 서명합니다. ad-hoc 서명은 빌드마다 바뀌어서 macOS가 매번 권한을 풉니다.

## 설정과 CLI

설정은 앱의 설정 창이나 `aguactl`로 바꿉니다. 전체 키는 [docs/SETTINGS.md](docs/SETTINGS.md)에 있습니다.

```bash
aguactl list                    # 설정 전체
aguactl set barScale 1.1        # 값 하나 바꾸기
aguactl notifs                  # 알림 묶음·요약·학습 점수(JSON)
aguactl start                   # 시작 메뉴 열고 닫기
aguactl status "Running tests" --progress 0.4
aguactl ask "Deploy now?" --options "Yes,No" --wait
```

## 개인정보

- 알림은 이 맥 안에서만 읽습니다. 요약을 켜면 안 읽은 알림 본문이 로컬 `codex exec`를 거쳐 그 CLI가 쓰는 모델로 갑니다. 끄려면 `aguactl set notifSummarize false`.
- 읽음 상태와 학습 점수는 `UserDefaults`와 `~/Library/Application Support/AppBar/`에만 남습니다.

## 알아 둘 것

- 비공개 API를 씁니다: `_AXUIElementGetWindow`(AX 창 → 창 ID), SkyLight 창 순서, MediaRemote(지금 재생). macOS 업데이트로 깨질 수 있습니다.
- 알림 DB 구조와 알림 센터 접근성 트리는 문서화되지 않은 것이라 macOS 27에서만 확인했습니다.
- 앱 화면 문구는 지금 한국어입니다.

## 라이선스

MIT
