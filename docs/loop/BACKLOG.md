# Backlog ativo do Hermes Mobile

Esta é a fonte única de trabalho acionável do Hermes Mobile. Decisões técnicas
duráveis ficam nos contratos em `docs/dashboard-api/` e no histórico Git; o que
já foi aceito ou decidido sem trabalho restante vai para o vault pessoal, em
"Histórico e decisões do loop".

Estados: `[ ]` aberto, `[~]` implementado com validação pendente, `[!]` bloqueado.
O plano de ataque de produto e interface está em
[PRODUCT_INTERFACE_PLAN.md](PRODUCT_INTERFACE_PLAN.md).

## Agora

1. **Aceites restantes.** A78 (voz com rascunho), B0 (Webapp e histórico),
   A106 (orientação e fila),
   A92 (conexão HTTP), A60 (cenários restantes de push), A91 (primeira chave
   SSH), A94 (contrato 0.22.5) e A104 (exportação no iOS). Veja os roteiros
   de aparelho em [USER_TESTING.md](USER_TESTING.md).
2. **Próximos trabalhos de produto.** Medir B9 para refinar subagentes e
   continuar a barra (A105) com os controles de envio (A106) e o contexto da
   conversa viva (A98/B10). A primeira entrega responsiva já está no app.

## Barra de mensagem

Itens que mexem no mesmo ponto da tela e devem ser trabalhados juntos, com um
desenho único para as pendências de A105 (design da barra), A78 (voz com texto),
A106 (controles de envio) e A98 (indicador de contexto). A bandeja de subagentes
de B9 e um possível painel de tarefas de B11 entram no mesmo desenho.

O composer fica em `chat_screen.dart` (`_Composer`, `_ComposerSurface`, `_ComposerSlot`,
`_ComposerButton`, `_ComposerAttachmentStrip`, `_ComposerTextAction`) e
`attachment_composer_controller.dart`.

- [ ] **A105 Refinar design, animações, alinhamento e responsividade da
  barra de mensagem.** Pedido do usuário em 2026-11-08: a barra tem
  probleminhas e limitações, e o espaço é pouco aproveitado para o lugar mais
  importante da tela. Começar por um levantamento no aparelho (capturas em
  tela estreita, texto a 180%, teclado aberto e fechado, paisagem, várias
  linhas de texto, tira de anexos cheia, gravação, turno em andamento,
  aprovação pendente) e anotar cada defeito de alinhamento, salto e corte,
  medindo a tinta e não a caixa do texto. Depois propor ao usuário um
  desenho da barra inteira, com referência no `design/Hermes.dc.html` e no
  Hermes Desktop (que leva modelo, esforço, microfone e voz na própria barra),
  definindo:
  - o que mora na barra e o que vai para um menu: anexar, voz, modelo e
    esforço, indicador de contexto (A98), comandos e as ações de envio de
    A106;
  - estados: vazio, digitando, com anexos, gravando, turno rodando, turno
    esperando subagente, sem conexão;
  - transições animadas entre estados (troca enviar/parar/microfone,
    crescimento do campo, entrada e saída da tira de anexos), respeitando
    movimento reduzido;
  - comportamento responsivo: altura máxima do campo, quebra dos controles em
    tela estreita e com fonte ampliada, alvos de toque de 48 dp.

  Primeira entrega aprovada e implementada em 2026-12-12. A barra usa a
  altura útil do chat para limitar o rascunho e recolher as ações secundárias
  no menu **Opções da mensagem**. Enviar e o microfone continuam acessíveis
  durante a edição. Os testes reproduzem teclado e fonte a 180% em retrato
  estreito e paisagem, incluindo a altura mínima medida no emulador. Ainda
  faltam o levantamento dos demais estados, a revisão do desenho completo e
  o indicador de contexto.

  Desvios relevantes de design pedem decisão. Critério de aceite: nenhum estado salta ou corta,
  rascunho e anexos sobrevivem a cada transição, e o leitor de tela anuncia
  cada controle.

  Rascunho já sobrevive à navegação enquanto o processo estiver vivo
  (`chat_drafts_provider.dart`). Decidir separadamente se deve sobreviver ao
  encerramento completo do app. Não gravar prompts não enviados em disco sem
  definir retenção, descarte e privacidade; nunca restaurar por meio de reenvio.

- [~] **A78 Gravar voz com texto já digitado.** Seleção múltipla aceita por
  Miguel em 2026-12-05. Desde 2026-12-12, o microfone fica disponível com
  rascunho preenchido. O teste de widget confirma que cancelar ou concluir
  preserva o rascunho e o envio põe a transcrição antes da legenda, junto com
  o arquivo anexado. O gravador nativo no emulador confirmou cancelamento e
  conclusão com o rascunho preservado. Falta aceite em aparelho com
  transcrição e envio pelo servidor do usuário.

- [~] **A106 Orientar e enfileirar mensagens durante o turno.** Desde 2026-12-02
  (commit `019d4d7`), a barra oferece **Orientar agora** para intervir no turno em
  curso e **Enfileirar mensagem** para iniciar outro turno depois. A fila fica
  no servidor com session authority e é reconciliada na reconexão. O fallback
  Runs oferece orientação quando anuncia `run_steer`. O contrato está no
  [mapeamento móvel](../dashboard-api/mobile-mapping.md).

  Falta validar em aparelho que toque repetido, rede instável, troca de
  conversa e retorno do segundo plano preservam a mensagem sem duplicá-la.
  `prompt.background` segue pendente de decisão.

## Segurança e distribuição

- [~] **A104 Validar exportação de downloads no iOS.** Miguel confirmou o
  download em 2026-12-05. Falta compilar em Mac e conferir exportação e
  cancelamento no seletor Arquivos do iOS.

- [~] **A91 Confirmar a primeira host key SSH.** Exibir fingerprint e exigir
  confirmação consciente antes de confiar e persistir a chave.

  Implementado em 2026-11-08: na primeira conexão o handshake para no estágio
  `confirmandoHost`; a tela mostra a impressão digital e o comando para
  conferi-la no servidor, com "Confiar e conectar" e "Cancelar". Sem resposta
  em 90 s, ou saindo da sessão, é recusa; só se fixa a chave depois do
  "confio" e da sessão de pé. Falta o aceite contra um SSH real
  ([USER_TESTING.md](USER_TESTING.md)).
- [~] **A92 Conectar a qualquer URL, com avisos de segurança.** Decidido pelo
  usuário em 2026-11-08: tirar a trava. Hoje o API Server só aceita HTTPS e o
  HTTP/WS em claro só vale para o Dashboard em `*.ts.net`; passa a valer
  qualquer esquema `http`/`https` e qualquer host, IP incluído, nas duas
  conexões. Em troca, avisos explícitos e não bloqueantes:
  - no formulário de conexão, ao digitar `http://`: a chave, a senha, o cookie
    e as mensagens trafegam legíveis por quem estiver na rede, a menos que ela
    já seja cifrada (Tailscale, VPN);
  - aviso mais forte para host público fora de tailnet/rede privada;
  - um selo persistente de "conexão sem TLS" em Ajustes e no diagnóstico,
    para o aviso não sumir depois do pareamento.

  Mantém: validação de certificado TLS (aceitar certificado inválido seria
  outra decisão), clientes sem seguir redirect (a credencial não sai para
  outro host) e a regra de credencial por origem (A81). Mexe na
  `network_security_config` do Android (cleartext liberado na base), no ATS
  do iOS, na validação de `hermes_connection.dart` e no texto de
  [seguranca-transporte-tailnet.md](../seguranca-transporte-tailnet.md), do
  README e do HANDOFF, que hoje descrevem a exceção restrita. Testes:
  aceitar `http://` com IP e host público, aviso presente em cada caso,
  nenhum aviso para `https://`.

  Implementado em 2026-11-09: HTTP/HTTPS em qualquer host ou IP nos dois
  acessos, aviso ao digitar HTTP e selo persistente em Ajustes e Captura de
  turno. Hosts fora de rede privada/tailnet recebem aviso reforçado; a
  classificação é apenas textual e não promete VPN. Certificados continuam
  validados pelo sistema; HTTP e handshake WebSocket recusam redirects.
  Android libera cleartext na base; iOS usa `NSAllowsArbitraryLoads`.
  Dashboard segue exigindo origem sem caminho/query/userinfo, e o API Server
  conserva prefixo de caminho. A política Host do servidor continua valendo.
  Falta aceite em aparelho e validação iOS em Mac.
- [ ] **A93 Preparar distribuição Android release.** Definir application ID,
  assinatura release sob custódia apropriada e canal de distribuição; não
  publicar APK release assinado com chave debug. O CI atual só constrói debug.
  Conferir permissões, status bar e safe areas em aparelho. Empacotar fontes
  e assets visuais críticos com licença/proveniência e verificar uma primeira
  abertura sem rede: a interface não deve depender de baixar fontes.

  A APK inclui as oito faces usadas de Newsreader e JetBrains Mono e as
  licenças OFL. O teste carrega todas as faces com downloads desabilitados,
  e a APK abriu no emulador em modo avião com Wi-Fi e dados desligados.
  Restam as decisões de identificação, assinatura e distribuição, além da
  validação de primeira instalação sem rede em aparelho físico.

## Produto e interface

- [ ] **A76 Ajustar o Markdown das ações no estilo Obsidian.** Reproduzir com
  mensagens reais onde ações, tarefas ou instruções em Markdown aparecem
  incorretamente no chat; comparar o texto original com a renderização e
  corrigir o parser/estilo sem perder semântica (listas de tarefas, callouts,
  links e blocos de código quando presentes). Critério de aceite: as ações
  ficam legíveis e distinguíveis no streaming e ao reabrir a conversa, sem
  expor Markdown cru nem alterar trechos de código ou texto comum. Precisa de
  mensagens reais de exemplo do usuário.

- [ ] **A111 Aplicar textura de papel no tema Manuscrito inteiro.** O
  [vídeo do Thymer](https://x.com/wcools/status/1952708420051566602?s=20)
  é referência de leitura, seleção fluida e material, não uma biblioteca a
  embutir. O [protótipo HTML](../../design/Hermes.dc.html) usa grão fino e
  variação tonal; no Flutter, `PaperTexture` acabou chapado depois de tentativas
  com ruído gerado em tempo real e gradiente suave.

  - Em branch experimental, comparar **chapado**, **fibra fina** e **fibra
    com variação tonal**. Candidato: [Paper 001](https://ambientcg.com/a/Paper001)
    ([CC0](https://docs.ambientcg.com/license/)), adaptado à paleta e preparado
    como imagem repetível sem emendas. O [Paper Texture](https://shaders.paper.design/paper-texture)
    e o [`PaperTextureView`](https://pub.dev/documentation/paper_shaders/latest/paper_shaders/PaperTextureView-class.html)
    são alternativas para calibrar e exportar uma amostra estática, não
    dependências de produção presumidas.
  - Criar primitiva compartilhada com asset local e `DecorationImage` +
    `ImageRepeat.repeat`, atrás do conteúdo. Cobrir fundos de tela, cabeçalhos,
    lista de conversas, chat, cards, composer, menus, Ajustes, bottom sheets e
    diálogos, com intensidades por superfície. Uma camada atrás do `Navigator`
    não cobre superfícies opacas. Preservar texto, seleção, ripple, fotos,
    código e sinalização de estados. Sem filtro global, ruído animado, troca
    de renderer ou mudança de Gateway.
  - Aceite: comparar com o fundo atual em chat, lista, Ajustes e sobreposições;
    verificar telas estreitas, texto ampliado e teclado, sem emendas visíveis
    nem cintilação ao rolar. Medir contraste sobre os pontos mais claros do
    grão (`faint` sobre `surface` já é ~2,88:1 no fundo chapado; revisar onde
    for texto funcional). Em Android físico, comparar UI/raster no Flutter
    DevTools com o mesmo roteiro de chat longo, scroll, streaming e abertura
    de sheet; capturas por si só não validam fluidez.

- [~] **A112 Criar baseline visual reproduzível da UI Flutter.** Reutilizar
  o [showcase Markdown](../../assets/dev/obsidian_markdown_renderer_showcase.md)
  e fixtures determinísticas para comparar capturas de chat, lista, composer
  e sheets em larguras e escalas de texto representativas. Começar pelo
  comparativo de A111 e pela regressão de seleção contínua em uma resposta
  (parágrafo → lista → código) durante streaming; preservar a seleção, a
  posição de leitura e a ordem do texto copiado. Capturas e diffs/goldens
  determinísticos são o critério inicial. Desde 2026-12-12, um teste seleciona
  parágrafo, lista e código, amplia a resposta e confere o texto copiado e a
  posição da rolagem. A seleção por toque agora rola a conversa ao arrastar
  a alça acima ou abaixo da área de leitura. Testes de widget copiam trechos
  antes fora do viewport, e o gesto foi observado no Android em uma resposta
  sintética de 70 parágrafos. A referência inclui oito imagens da lista, do
  chat, da barra com teclado simulado e da folha Recursos, em 390 dp com fonte
  a 100% e 320 dp com fonte a 180%. A mesma fixture roda no emulador e no teste.
  A comparação exata e a atualização estão em [SMOKE.md](SMOKE.md). A medição
  visual das variantes de textura segue em A111. Juiz visual local é opcional e
  não substitui revisão em aparelho. Não reabrir o port Capacitor nem criar
  uma fila separada de fidelidade visual ao Claude: a referência corrente de
  Markdown é o Manuscrito/Obsidian, com regressões funcionais em A76.

- [~] **A94 Acompanhar o contrato do Hermes 0.22.5.** Implementado em
  2026-10-31. Falta: aceite no aparelho (folha de Modelo, Contexto e Skills
  contra o servidor real); relatar ao `hermes-agent` o `500` de `/v1/skills`
  (chamada com `include_editorial`); e decidir se o fallback Runs deve tratar
  `clarify.request`/`/v1/runs/{id}/clarify`. A orientação no fallback Runs
  já entrou pelo A106 quando a API anuncia `run_steer`.

- [!] **A42 Ícone e splash.** Aguarda arte ou direção visual aprovada pelos
  mantenedores. Não gerar nem substituir a identidade sem esse insumo.

## Recursos do runtime 0.22.5

Aprovados em 2026-11-01 a partir de
[oportunidades-0.22.5.md](../hermes-api/oportunidades-0.22.5.md). Antes de
implementar cada um, medir o contrato no `hermes-agent` e registrá-lo;
operações destrutivas pedem confirmação explícita na interface.

- [ ] **A98 Contexto da conversa viva.** Autorizado pelo usuário em
  2026-11-08: o app passa a chamar `session.usage` e
  `session.context_breakdown` pelo `/api/ws`. Os dois são de leitura e o
  gateway já os atende (o Desktop usa); a "allowlist" que travava era a do
  próprio app, então nada muda no servidor. Mostrar o uso de contexto da
  conversa aberta (quanto da janela está ocupado e por quê) na barra de
  mensagem, junto do seletor de modelo, com o detalhe na folha de detalhes;
  o lugar exato sai do desenho de A105. Medir antes o retorno no 0.22.6:
  `usage` opcional e `plan_gauge` (`events.py:318-351`); billing do Nous não
  foi medido e não entra sem medir. A parte HTTP (Ajustes › Uso por período)
  já foi aceita.

## Notificações

- [~] **A60 Notificações do Hermes e canal arbitrário do agente.** Push por
  UnifiedPush + ntfy self-hosted + plugin `server/mobile-push`. Plugin instalado
  e habilitado em 2026-11-09; Miguel confirmou avisos Android de conclusão e
  pergunta `clarify` com o app fora de foreground/fechado. Isso não aprova
  todos os cenários: seguem em [USER_TESTING.md](USER_TESTING.md) os testes de
  falha, aprovação/sudo e limpeza, deep link, tela bloqueada e revogação.
  Arquitetura e limites em
  [NOTIFICATIONS_ARCHITECTURE.md](NOTIFICATIONS_ARCHITECTURE.md). iOS fica
  sem push pelo transporte atual. Canal arbitrário do agente continua futuro,
  com regra explícita e confirmada; não é capacidade já entregue.

O [catálogo de eventos e live run](NOTIFICATION_EVENTS_AND_LIVE_RUN.md)
registra o levantamento de 2026-11-09, fontes, limitações e critérios de aceite.
Os itens abaixo estão **planejados, não implementados**, sem alterar a ordem
atual de trabalho nem autorizar mudanças de infraestrutura:

- [ ] **A107 Base durável e contrato de notificações.** Evoluir o envelope com
  identidade de execução/instância, sequência/TTL e recursos sem sessão;
  preservar v1 e implementar outbox/inbox autenticadas, dedupe/retry persistentes,
  preferências e criptografia obrigatória para eventos novos. Provar a identidade
  TUI antes de tratar sessão/turno como `run_id`. Escopo e aceite na seção 8 do
  catálogo; base compartilhada de A108/A109.
- [ ] **A108 Avisos do ciclo de vida dos serviços.** Observador fora dos processos
  alvos para Messaging Gateway, Dashboard/TUI e relay; ready, stop/failure,
  recuperação, restart correlacionado e update success/partial/failure via
  receipts. Saúde antes de anunciar pronto; `gateway.ready` e
  `gateway_updated_at` não identificam boot. Queda do Pi inteiro exige caminho
  independente para aviso durante a queda; topologia atual só permite tentativa
  prévia e recuperação. Sem patch no Core nem instalação neste levantamento.
- [ ] **A109 Acompanhar execução ao minimizar.** Um cartão ongoing silencioso,
  atualizado no mesmo slot só em background, com estado real, cronômetro e
  abertura da conversa. Provar produtor de snapshots, watch lease por aparelho,
  correlação TUI e compatibilidade headless; retirar ao voltar/concluir, respeitar
  dispensa e impedir regressão por push atrasado. Sem percentual inventado nem
  WS Flutter permanente. Android Live Updates promovidas são melhoria opcional,
  não garantia de chip/Now Bar. Depende da base A107 e das medições do catálogo.
- [ ] **A110 Categorias adicionais opt-in.** Depois da base, integrar filhos e
  tarefas (B9/B11/B14), jobs do scheduler real, Kanban, pressão de recursos e
  regras confirmadas do agente. Evitar aviso por ferramenta/token, preservar
  quiet hours e distinguir erro temporário de falha terminal. Nenhuma categoria
  nova é habilitada automaticamente.

## Gateway TUI e runtime

- [ ] **B9 Subagentes como no Hermes Desktop.** A primeira versão (bloco
  "Subagente i/n" na timeline, implementada em 2026-11-08 contra o contrato
  do 0.22.6) foi testada pelo usuário e precisa de refino. Direção, a partir
  da captura do Desktop enviada no mesmo dia:

  1. **Cartão na conversa**, no ponto em que a delegação aconteceu: ícone de
     estado animado, a tarefa numa linha truncada, selo do modelo do
     subagente, tempo decorrido correndo e um botão de expandir; abaixo, em
     mono, a ferramenta em curso (`Terminal("date --iso-8601=ns")`). Borda
     fina em tom de destaque e fundo levemente tingido. A fala do agente
     principal continua abaixo do cartão.
  2. **Bandeja acima do composer**, recolhível: cabeçalho "1 subagente" (ou
     "N subagentes") com seta e atalho para abrir; cada linha mostra estado,
     tarefa, ferramenta em curso e tempo. Serve para acompanhar o que roda
     em segundo plano sem rolar a conversa. Some quando não há subagente
     ativo.
  3. **Turno pai que espera**: quando o agente principal encerra a fala e
     deixa a delegação rodando, a conversa mostra uma linha de estado
     ("Retoma quando a tarefa em segundo plano terminar"), e o agente
     principal volta a falar quando ela acaba.

  Consequências para o código atual: hoje o fim do turno fecha os subagentes
  abertos (`settleTurnTools`), o que está errado para delegação em segundo
  plano; o ciclo de vida do subagente passa a ser da conversa, não do turno.
  Medir antes no 0.22.6, disparando a rotina da captura ("execute a rotina
  de teste de tools por subagente, nove chamadas de terminal"): se frames
  `subagent.*` chegam depois do fim do turno pai, como a retomada do pai é
  anunciada, se o frame traz o modelo (o contrato medido não lista; sem o
  campo, o selo some) e o que `subagent.list` devolve para repovoar a bandeja
  ao reconectar (método fora da allowlist do app: pede decisão antes de
  usar). Tempo decorrido conta localmente desde o primeiro frame e fecha com
  `duration_seconds`. Tocar no cartão ou na linha abre o detalhe (tarefa
  inteira, ferramentas, resumo). Continua valendo: nada do subagente vira fala
  do assistant, e o histórico persistido não traz os frames (reabrir não
  inventa bloco). Relaciona-se com B14.

- [~] **B0 Validar o live chat contra o runtime publicado.** A Webapp isolada
  com session authority foi validada no emulador Android contra 0.23.5. O
  adaptador legado foi validado contra `hermes serve` 0.23.5. Falta aceitar
  os dois modos em aparelho físico, incluindo reabrir uma conversa concluída
  pelo histórico do Dashboard. Roteiro em [USER_TESTING.md](USER_TESTING.md).

- [ ] **B10 Tratar eventos novos do `0.20.1`.** Com A98 autorizado:
  `session.usage` como evento atualiza o mesmo indicador de contexto de A98,
  e `sessions.changed` (sem payload) recarrega a lista de conversas quando
  ela estiver visível, com debounce. Avaliar também os campos adicionais de
  `session.info`. Nenhum dado sem semântica e tratamento seguro confirmados
  vira texto do assistant ou configuração editável.

- [ ] **B14 Tirar subagents da listagem plana e agrupá-los no chat pai.**
  Manter a lista principal só com conversas humanas e exibir no chat pai um
  grupo recolhível de subagents com estado, resumo e acesso aos detalhes, sem
  apagar sessões ou misturar transcrições na fala da Claudia. O vínculo por
  `parent_session_id` sozinho NÃO identifica subagent (branches, resets e
  compressão também são filhos). No 0.22.5, `GET /api/sessions` oculta
  subagents por padrão e cada sessão traz `is_internal_child`, o marcador
  seguro. Antes de prometer agrupamento histórico, validar endpoint autorizado
  de filhos persistidos, paginação, parentesco após compressão e reconexão;
  se não houver metadados suficientes, manter a linha acessível em vez de
  ocultá-la. Qualquer API nova para histórico exige decisão separada. Precisa
  medir eventos disparando turnos no servidor do usuário.

- [ ] **B11 Painel de tarefas por turno.** Medir primeiro `todo.updated` no TUI
  Gateway real: payload, IDs estáveis, vínculo com sessão/turno, ordem,
  parentesco, estados e comportamento em reconexão/histórico. Só então criar um
  modelo Dart e um painel responsivo de leitura com **Tarefas X/Y**. A primeira
  versão não cria, edita, reordena nem conclui itens: qualquer mutação exige RPC
  e autorização confirmados pelo contrato. Pode dividir a bandeja acima do
  composer com B9.
