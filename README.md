# DeskBridge

Control a Windows PC with your Mac's keyboard and mouse. Push the cursor past the edge of the Mac screen to move to Windows, and use Mac shortcuts such as ⌘C and ⌘Tab there.

맥의 키보드와 마우스로 옆에 있는 윈도우 PC를 조작한다. 커서를 맥 화면 끝으로 밀면 윈도우로 넘어가고, 윈도우에서도 ⌘C, ⌘Tab 같은 맥 단축키와 한/영 전환을 쓸 수 있다.

> 개발 초기 단계다. 맥 한 대와 윈도우 11 PC 한 대에서만 확인했다. 설치 파일은 없고 직접 빌드해야 한다.

## 보안
- 두 PC는 같은 네트워크에서 직접 통신하고, 입력은 AES-256-GCM으로 암호화한다. 자세한 내용은 [PROTOCOL.md](PROTOCOL.md)에 있다. 외부 보안 검토는 받지 않았다.
- 연결 키를 아는 사람은 맥에 윈도우 PC인 것처럼 접속해 전달되는 입력을 받을 수 있다. 키를 공유하지 않는다.
- 로그에는 연결과 전환 상태만 남기고, 누른 키는 남기지 않는다.

## 맥
```
mac/build-app.sh
```
`mac/build/DeskBridge.app`을 열고 손쉬운 사용 권한을 허용한다. 메뉴바 아이콘의 "윈도우 연결 정보…"에 주소와 연결 키가 있다.

- 메뉴에서 고른 쪽 화면 끝으로 커서를 밀면 윈도우로 넘어가고, 반대로 밀면 돌아온다
- ⌃⌥⌘Space: 맥 ↔ 윈도우 전환
- ⌃⌥⌘Esc: 맥으로 바로 돌아오기
- Caps Lock 또는 오른쪽 Option: 윈도우 한/영 전환

연결이 끊기거나, 맥이 잠자기에 들어가거나, 암호 입력 보호가 켜지면 자동으로 맥으로 돌아온다. 입력 처리 부분이 약 3초간 멈추면 앱이 스스로 종료해 입력을 돌려준다.

## 윈도우 (.NET 10 SDK로 빌드)
```
dotnet publish windows/App -c Release -o windows/dist
```
`windows/dist/DeskBridge.exe`를 실행해 맥 주소와 연결 키를 입력한다. 윈도우 10/11 x64용이며 .NET 10 데스크톱 런타임이 필요하다.

## 윈도우에서 쓰는 맥 단축키
왼쪽 ⌘는 Ctrl, 오른쪽 ⌘는 윈도우 키, 왼쪽 ⌥는 Alt다. 메뉴의 "윈도우에서 맥 단축키 사용"으로 끌 수 있다.
다르게 바뀌는 조합은 `windows/Core/ShortcutSink.cs`의 `Translate`에 있다.

## 테스트
- 맥: `cd mac && swift test`
- 양쪽 통신(실제 입력 없이): `swift run BridgeTestServer 47900 <키>`를 켜고 `dotnet run --project windows/Probe -- 127.0.0.1 47900 <키>`

## 아직 안 되는 것
- 관리자 권한으로 실행된 창, UAC 창, 잠금 화면 조작
- 트랙패드 제스처와 음량 같은 미디어 키는 맥에 그대로 적용된다.
- 클립보드 공유, 자동 실행, 윈도우 화면을 맥 창에 띄우기

## 네트워크
윈도우 PC가 2.4GHz Wi-Fi를 쓰면 커서가 끊길 수 있다. 앱이 움직임을 고르게 펴고, 조작 중에는 약 4Mbps의 채움 데이터를 보내 무선 랜이 절전에 들어가지 않게 하지만 완전히 없애지는 못한다. 유선이나 5GHz를 권한다.

## 라이선스
[MIT](LICENSE)
