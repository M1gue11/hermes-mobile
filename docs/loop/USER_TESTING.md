# Validações pendentes em aparelho

## Tinta durante streaming de Markdown

- Conferir em aparelho que o parágrafo simples em escrita deixa um rastro de
  tinta molhada atrás da marca: cada glifo nasce transparente e seca em ~340 ms
  (`HermesMotion.revelar`, `curvaTinta`), varrido por uma frente contínua mesmo
  quando os tokens chegam em rajadas. O rastro alonga com escrita rápida e
  some quando o modelo pausa. Prefixo seco estável, spinner nítido. Movimento
  reduzido, navegação acessível ou `TickerMode` desligado: tinta imediata.
- Itálico, negrito e reescrita de markdown parcial (`**ne` → `ne`) seguem
  animados sem reapagar o que já estava visível. Listas, tabelas, código e
  callouts continuam instantâneos. Retomada com parágrafo já longo (>24
  caracteres) e histórico chegam prontos.
- Fim do turno: a marca sai na hora, a cauda termina de secar e só então vira
  `MarkdownBody` (teto de ~1 s). Não deve haver estalo nos últimos glifos.
- Enviar prosa longa com acentos/emoji, negrito e links; observar rajadas,
  quebra de linha e término/cancelamento. O texto completo deve chegar sem
  fila artificial (a frente salta se ficar mais de 160 caracteres atrás), e o
  prefixo já lido não deve piscar. Selecionar/copiar texto e rolar para cima
  durante a resposta: a posição de leitura deve ser preservada.
- Validar a fluidez e consumo no S23 com a APK desta branch; os rasters e testes
  de widget não medem o desempenho da GPU real do aparelho.

Este arquivo contém **somente** roteiros ainda pendentes de aceite em aparelho.
Após validação, registrar o resultado na mudança correspondente, atualizar
[BACKLOG.md](BACKLOG.md) e remover o roteiro daqui. O Git preserva o histórico,
e os aceites consolidados ficam no vault pessoal, em "Histórico e decisões do
loop" do projeto Hermes Mobile.

## [ ] Gateway Webapp — Legacy e Webapp isolada

No emulador Android, a Webapp v0.23.5 isolada passou pareamento, criação pelo
gateway, envio com `.txt`, resposta com execução de ferramenta e retorno do
segundo plano após o socket fechar durante o turno. O histórico persistiu cada
prompt uma vez. O modo legado passou a validação do adaptador contra o
`hermes serve` v0.23.5. O roteiro em aparelho físico segue pendente.

- Pareie cada modo e abra uma conversa retomada; confira mensagens anteriores.
- Envie uma mensagem uma vez e confira o recibo enfileirado e a resposta.
- Durante uma resposta, confira uma ferramenta ao vivo e sua saída.
- Coloque o app em background, retorne e confira a continuidade do turno.
- Interrompa a conexão e reconecte; confira que o texto não foi enviado outra vez.
- Prepare um anexo simples e envie uma mensagem que o referencia.

## [ ] A105/A78 — barra compacta e voz com rascunho

No emulador, uma conversa sintética confirmou o menu em paisagem, Enviar e
o microfone com pouca altura e o rascunho preservado ao cancelar e concluir
a gravação nativa. Transcrição e envio no servidor ainda exigem aceite.

- Em tela estreita, use fonte a 180%, abra o teclado e digite um rascunho de
  várias linhas. Repita em paisagem. Confira Enviar e o microfone acima do
  teclado, o rascunho rolável e o acesso a Modelo, Recursos e Máquina no menu.
- Com texto e arquivo anexado, grave e cancele. Confira que o rascunho e o
  arquivo permanecem. Grave de novo, conclua e envie. Confira que a mensagem
  tem o arquivo e inclui a transcrição antes do texto digitado.
- Confira com TalkBack as ações do menu, Gravar, Cancelar, Concluir e Enviar.

## [ ] A106 — orientar o turno e enfileirar mensagens

- Durante uma resposta, envie um texto com **Orientar agora**. Confira a
  intervenção na timeline e a continuidade do mesmo turno.
- Na Webapp com session authority, toque **Enfileirar mensagem** durante uma
  resposta. Confira a indicação na fila e a abertura de um único turno novo
  após o atual. Repita com toque rápido, perda de rede, troca de conversa e
  retorno do segundo plano.
- No fallback Runs com `run_steer`, confira **Orientar agora** e a recusa
  quando o turno já terminou. O menu deve oferecer fila apenas quando o
  gateway anuncia suporte.

## [ ] A104 — exportar downloads no iOS

- Em Mac, compile a versão iOS. Baixe um `MEDIA:` que aponte para um arquivo
  permitido no servidor, salve pelo seletor Arquivos e confira o conteúdo.
- Cancele a transferência e a exportação em tentativas separadas. Confira o
  estado mostrado na conversa e repita a operação.

## [ ] A92: HTTP com avisos de transporte

- Em Conexões, digite HTTP com IP privado e com host público: ambos mostram
  **Conexão sem TLS**, e o público tem aviso reforçado. Trocar para HTTPS
  remove o aviso do formulário. A conexão não é bloqueada por ser HTTP.
- Configure um servidor HTTP cujo Host header aceite o endereço escolhido.
  Ajustes e Captura de turno continuam mostrando **Conexão sem TLS** depois
  de salvar, fechar e reabrir o app; o aviso identifica API Server/Dashboard.
- Troque origem de uma URL e deixe o segredo vazio: o app ainda exige a nova
  chave/senha. HTTPS com certificado inválido continua recusado.
- iOS: compilar em Mac e verificar HTTP por IP e HTTPS com certificado válido.

## [ ] A60: aceites restantes de notificações

Plugin instalado em 2026-11-09. Já confirmados por Miguel no Android:
recebimento do teste; conclusão de turno e pergunta `clarify` também com o app
fora de foreground/fechado. Não repetir esses passos como se faltasse instalação;
revalidá-los somente se houver mudança relevante. Falha, limpeza por resolução,
deep link, tela bloqueada e revogação não são automaticamente aprovados por isso.

Pré-requisitos para reproduzir em outra instalação: instalar e habilitar
`server/mobile-push`, verificar ativação tanto no gateway quanto no Dashboard e
configurar o distribuidor. No ntfy `deny-all`, publicação e assinatura são
permissões diferentes: escrita anônima limitada a `up*` só com autorização do
operador, leitura autenticada por conta dedicada. Não liberar leitura anônima
nem copiar senha para logs/documentação.

- Confirme o app ntfy apontando para a instância configurada, o aparelho
  registrado e a indicação de criptografia no Hermes Mobile.
- Gere uma falha terminal controlada em ambiente de teste: o aviso corresponde
  à falha remota, não à desconexão do observador nem a falha do botão Parar.
- Abra pelo toque uma notificação de conversa já recebida: a conversa correta
  abre sem enviar prompt nem executar ação.
- Peça operação de teste que exija aprovação, sem provocar mudança perigosa, e
  feche o app: chega aviso urgente. Resolver por outro cliente apaga **aquele**
  aviso. Teste também a limpeza do aviso de `clarify`; não pedir/registrar senha
  de sudo apenas para produzir uma notificação.
- Com a conversa aberta na tela, um turno dela não gera aviso; um turno de
  outra conversa gera.
- Na tela bloqueada, confira apresentação privada sem conteúdo sensível e
  registre versão Android/One UI. Esse teste ainda não foi confirmado.
- Desligue a chave: o aparelho some de `GET /api/plugins/mobile-push/devices`
  e nenhum aviso chega mais; reativar deve reinscrever sem duplicação.
- Registre swipe nos recentes separadamente de **Force stop**, e perda de
  rede/Tailscale/retomada separadamente da entrega online já observada.

Lifecycle dos serviços e cartão de acompanhamento ainda **não estão na APK**;
matriz para implementação futura em
[NOTIFICATION_EVENTS_AND_LIVE_RUN.md](NOTIFICATION_EVENTS_AND_LIVE_RUN.md).

## [ ] A91: confirmar a primeira chave SSH

- Em Máquina, toque "Esquecer a chave antiga" se houver uma fixada, e
  conecte. A conexão para em "CONFERIR CHAVE" mostrando `SHA256:...`.
- No servidor, `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` deve
  imprimir a mesma impressão. "Cancelar" volta a desconectado sem fixar nada;
  conectar de novo pergunta outra vez.
- "Confiar e conectar" abre o shell; a impressão aparece como fixada e a
  próxima conexão não pergunta mais.
- Deixe a pergunta aberta por mais de 90 s: a conexão é cancelada.
