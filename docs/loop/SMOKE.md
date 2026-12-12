# Roteiro de smoke no emulador

Este arquivo guarda somente procedimentos reutilizáveis e o percurso mínimo da
build atual. Aceites manuais específicos ficam em [USER_TESTING.md](USER_TESTING.md).
Registre resultados de aceites no backlog e na mudança correspondente.

## Instalar a build atual

```powershell
flutter build apk --debug
adb -s emulator-5554 install -r build\app\outputs\flutter-apk\app-debug.apk
adb -s emulator-5554 shell am start -n com.example.hermes_mobile/.MainActivity
```

Prefira `flutter build apk` com `install -r` a `flutter run`, pois o processo em
segundo plano não informa de modo confiável se compilou. Use `--release` quando
estiver avaliando tipografia ou desempenho e `--debug` para desenvolvimento.

Para conferir que a instalação nova pegou:

```powershell
Get-ChildItem build\app\outputs\flutter-apk\ | Select-Object Name,LastWriteTime
```

O pareamento sobrevive a `install -r`, porque a conexão fica no
`flutter_secure_storage` e os dados do app são preservados. Se a tela de conexão
aparecer, pare e peça ao usuário para preencher a chave no aparelho.

## Capturar tela

```powershell
adb -s emulator-5554 shell screencap -p /sdcard/shot.png
adb -s emulator-5554 pull /sdcard/shot.png <destino>.png
```

Use esse par, e não `adb exec-out screencap -p > arquivo.png`: o redirecionamento
do PowerShell pode tratar a saída como texto e corromper o PNG.

## Selecionar uma resposta maior que a área visível

1. Abra uma resposta sintética que ocupe mais de uma tela. Faça um toque
   longo em uma palavra perto do fim da resposta.
2. Arraste a alça de início para além do topo da área da conversa. A lista
   deve rolar para cima e manter a palavra do toque longo na seleção. Copie e
   confira que o trecho anterior, antes fora da tela, está presente.
3. Repita com a alça de fim na borda de baixo. O trecho copiado deve manter
   a ordem de leitura, e a conversa deve ficar na posição escolhida.

## Comparar referências da interface

As oito imagens em `test/visual/goldens/` usam dados sintéticos e um trecho do
showcase Markdown nas rotas reais. Cobrem Conversas, chat, barra com a altura
do teclado simulada e a folha Recursos. Os perfis são 390 × 844 dp com fonte a
100% e 320 × 700 dp com fonte a 180%. As fontes do app e os ícones Material
são carregados antes da captura. Glifos que dependem da fonte de fallback do
Android podem aparecer diferentes no renderizador de teste.

Para comparar com os PNGs, use Flutter 3.44.6 e o renderizador de teste no
Windows, ambiente em que a referência foi gerada. A suíte normal verifica o
fluxo e o layout nas duas escalas. A comparação pixel a pixel é explícita
porque o raster pode variar entre sistemas.

```powershell
flutter test --dart-define=HERMES_VISUAL_BASELINE=true test/visual/visual_baseline_test.dart
```

Quando a interface mudar de propósito, acrescente `--update-goldens` ao
comando e revise os PNGs alterados. A fixture pode ser aberta sem servidor no
Android com `flutter build apk --debug --target tools/visual_baseline_main.dart`.
Esse comando grava no mesmo caminho da APK normal. Ao concluir o smoke, use
o comando de instalação normal no início deste roteiro.

## Interagir

```powershell
adb -s emulator-5554 shell input tap <x> <y>
adb -s emulator-5554 shell input swipe 670 1800 670 500 120
adb -s emulator-5554 shell input swipe 670 600 670 1900 130
adb -s emulator-5554 shell "dumpsys activity activities | grep topResumedActivity"
```

Uma imagem lida pode vir reduzida; ajuste as coordenadas ao tamanho efetivo
antes de usar `tap`. `input text`
não aceita espaço: use `%s`. Depois de digitar, dispense o Gboard antes da
captura com `keyevent 4`, lembrando que na conversa isso também pode voltar para
a lista.

## Percurso mínimo

1. A lista abre com `GATEWAY · ONLINE` e sessões reais, quando houver conexão.
2. Filtros e abertura de conversa não exibem bolhas vazias nem uma sessão vazia
   duplicada.
3. Uma conversa longa abre no fim; envio, streaming e cancelamento preservam a
   ordem e o conteúdo visível.
4. Renomear, excluir e voltar para a lista persistem depois de reabrir a rota.
5. Executar somente os casos afetados da fila em [USER_TESTING.md](USER_TESTING.md)
   e registrar o resultado no backlog antes de remover o roteiro aceito.

## Ordem de ferramentas no chat live

Execute em uma conversa de teste pelo transporte Dashboard/TUI, sem delegação.
Peça ao agente cinco ciclos sequenciais com `terminal(date --iso-8601=ns)`
e, somente entre ciclos, `terminal(sleep 2)`. Não paralelizar: são cinco
timestamps intercalados com quatro esperas, nove chamadas no total. O intervalo
real entre timestamps pode exceder dois segundos devido ao processamento.

- Verificar que cada chamada aparece ao vivo na ordem certa e que cada saída
  está associada à chamada correta, sem duplicação nem omissão.
- Repetir passando por background/foreground durante um ciclo. O turno deve
  reconciliar como concluído. Ao reabrir, conferir a ordem e os dados que o
  histórico do servidor realmente persistiu, sem inventar progresso live.
- A rotina valida sequência e associação de eventos, não autenticação, push
  ou equivalência entre Dashboard/TUI e Runs/SSE. B0 e B9 ficam no
  [backlog](BACKLOG.md); os aceites de cada versão, em [USER_TESTING.md](USER_TESTING.md).

## Segurança

Nunca use `adb input text` para senha, chave, cookie ou ticket. Segredos não
entram em terminal, log, screenshot, teste ou documentação. O usuário deve
preencher qualquer credencial no aparelho.
