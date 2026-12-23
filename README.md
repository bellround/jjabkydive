# jjabkydive

지금 보고 있는 맥 화면에서 바로 Claude에게 일을 시키는 개인용 앱. 화면 오른쪽 위 입력창에 명령하면 Claude가 현재 앱을 읽고 답하거나, 승인을 받고 직접 클릭·입력한다. 답은 입력창 아래 네모 박스에 잠깐 떴다가 사라진다.

API 키를 쓰지 않는다. 이 맥에 로그인된 Claude Code의 요금제 한도를 쓰며, Claude Code와 한도를 나눠 쓴다. 본인만 사용할 것. 내 로그인으로 다른 사람에게 제공하는 것은 [허용되지 않는다](https://code.claude.com/docs/en/legal-and-compliance).

## 설치

필요한 것: macOS 26, Xcode Command Line Tools, [uv](https://docs.astral.sh/uv/), Claude Code(`~/.local/bin/claude`)

```bash
claude auth login   # 요금제 계정으로 로그인
./build.sh
open build/Jjabkydive.app
```

시스템 설정 > 개인정보 보호 및 보안에서 Jjabkydive를 켜고 앱을 다시 실행한다.

- **손쉬운 사용**: 화면 글자 읽기, 클릭, 입력, `Esc` 중지
- **화면 및 시스템 오디오 녹음**: 스크린샷(오디오는 쓰지 않음)

## 사용

| 키 | 동작 |
|---|---|
| `⌃⇧Space` | 입력창 열기/숨기기 |
| `Enter` / `⇧Enter` | 보내기 / 줄바꿈. 한글 조합 중의 `Enter`는 글자만 확정 |
| `Esc` | 작업 중지. 승인 대기 중이면 거절. 쉬는 중이면 답변 박스, 그다음 입력창 숨기기 |

답변 박스는 글 길이에 따라 5~40초 떠 있고, 마우스를 올려두면 사라지지 않는다. 승인 질문은 답할 때까지 남는다. 놓친 답은 메뉴바의 "마지막 답변 다시 보기"로 본다. 사라져도 대화 맥락은 이어진다.

작업 중에 새 글을 보내면 하던 일을 멈추고 새 질문으로 넘어간다. 새 대화, 승인 방식, 모델, 단축키는 메뉴바 아이콘에서 바꾼다.

### 승인

`응`, `ㅇㅇ`, `네`, `ok`, `진행`처럼 딱 그 말만 답해야 승인된다. 다른 말을 붙이면 수정 요청으로 처리한다.

- **작업 시작 때 한 번**(기본): 계획을 한 번 승인하면 끝까지 진행. 계획에 없던 위험 동작이 필요해지면 다시 묻는다.
- **위험한 것만**: 전송·삭제·결제 버튼, Enter, Delete, 대부분의 단축키, 좌표 클릭, 터미널 줄바꿈, 앱 열기 전에 묻는다.
- **매번**: 모든 조작 전에 묻는다.

## 한계

- 위험 판단은 버튼 이름과 키를 기준으로 한다. 이름이 특이한 버튼은 놓칠 수 있다.
- 코드 편집기는 내장 터미널과 구분하지 않고 터미널로 취급한다. 여러 줄 입력도 위험 동작이 된다.
- Figma 캔버스처럼 글자 정보가 없는 앱은 스크린샷과 좌표에 의존해 부정확하고 한도를 더 쓴다.
- 화면 내용은 Claude로 전송된다. 대화 기록은 디스크에 저장하지 않는다.

## 개발

```bash
cd agent && uv run test_agent.py                              # 승인 검사
build/Jjabkydive.app/Contents/MacOS/Jjabkydive --self-check   # 좌표, 화면 버전, 중지
```

문제가 생기면 `~/Library/Application Support/jjabkydive/agent.log`를 본다. 설계는 [docs](docs/superpowers/specs/2026-12-23-jjabkydive-design.md)에 있다.
