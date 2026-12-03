# Mapeamento para o Hermes Mobile

Esta matriz registra decisões de integração e risco para as APIs do Dashboard.
Ela não amplia permissões só porque uma rota aparece no inventário. O endpoint e
o transporte são configurados para cada instalação; HTTP sem TLS só é adequado
quando a rede e a política do servidor o permitem.

| Rotas / categoria | Decisão | Justificativa | Auth / risco |
| --- | --- | --- | --- |
| `/api/auth/providers` | candidata | Pode informar a tela de bootstrap, se a arquitetura de login remoto for aprovada. | Exceção pública do gate; inventário de provedores não substitui um fluxo mobile de identidade. |
| `/auth/password-login` | adotada para anexos | Bootstrap da sessão do Dashboard usado por arquivo e voz. | URL, usuário, senha e cookies somente no armazenamento seguro; credencial recusada é removida. |
| `/api/auth/me` | candidata condicional | Somente para estado da sessão do Dashboard; não representa a identidade do API Server. | Depende do cookie da sessão; 401 usa envelope do Dashboard. |
| `/api/auth/ws-ticket` | necessária internamente | Necessária para o transport `WS /api/ws` após sessão cookie válida. | Ticket de uso único e TTL curto; nunca expor, persistir ou reutilizar. |
| `/api/audio/transcribe` | adotada para voz | Transcreve a gravação local; somente o texto segue como fala do usuário. | Sessão cookie, limite local de 25 MB e timeout longo; áudio não vira anexo no prompt. |
| `POST /api/audio/speak` | adotada para leitura | Devolve `data_url` de áudio para o player. Se a rota responder 404 ou 405, a Webapp pode sintetizar por `WS /api/audio/speak-stream`. | Cookie no REST e ticket de uso único com `socket=speak-stream` no fallback. |
| `/auth/logout` | candidata futura | Habilitar somente depois da arquitetura de sessão do Dashboard estar aprovada. | Invalida a sessão cookie; ainda não habilitar. |
| `/api/status`, `/api/system/stats`, `/api/logs` | adotadas | Alimentam o indicador e a tela de estado do servidor. | Chamadas na origem pareada do Dashboard. |
| `/api/model/options` | adotada no API Server | Inventário do seletor de modelos. | Usa a mesma chave das rotas `/v1`. O catálogo é contextual ao perfil. |
| Sessões e histórico | gateway TUI por allowlist | Usar `WS /api/ws` para fidelidade ao Desktop, conforme o contrato MVP observado. | Sessão cookie do Dashboard e ticket efêmero; somente métodos allowlisted. |
| Skills e toolsets | adotadas | Inventários em `GET /v1/skills` e `GET /v1/toolsets`. Conteúdo e ativação de skills e configuração de toolsets usam `/api/skills*` e `/api/tools/toolsets*` do Dashboard. | Bearer no API Server e cookie no Dashboard. |
| Chat e streaming | gateway TUI por allowlist | `WS /api/ws` preserva texto, tools, reasoning e prompts interativos do Desktop. | O ticket é interno e de uso único; `:8642` permanece alternativa de compatibilidade/Runs, não substituto de reasoning nativo. |
| `file.attach` | adotado para anexos | Prepara somente o arquivo escolhido no aparelho e devolve `ref_text`. | Limite local de 25 MB, confirmação explícita e `session_id` live. |
| Demais arquivos e filesystem | não integrar | Acesso amplo ao host do Desktop exige análise própria de escopo e autorização. | Alto risco de dados e execução remota. |
| Terminal e shell | não integrar | Execução e leitura de terminal no host permanecem fora do escopo. | Alto risco de execução remota e dados. |
| Git e worktrees | não integrar | Operações alteram repositórios no host do Dashboard. | Alto impacto operacional. |
| Configuração, env e providers | não integrar | Inclui configuração e possíveis segredos/validação de provedores. | Risco de credenciais e alteração de ambiente. |
| Credenciais e pool | não integrar | Gestão de material sensível não pertence ao cliente mobile. | Risco crítico. |
| Reinício do gateway | adotado | `POST /api/gateway/restart` e `GET /api/actions/gateway-restart/status`. | Sessão do Dashboard. |
| Profiles | não integrar | Profiles são configuração do host e podem afetar identidade/modelos. | Exige decisão explícita de produto e autorização. |
| Rotinas | adotadas | `/api/jobs` do API Server lista, cria, pausa, retoma, dispara e remove rotinas. | Usa a chave do API Server. |
| MCP | adotadas | `/api/mcp/servers` lista servidores. As rotas `/{name}/enabled` e `/{name}/test` ativam e testam. | Sessão do Dashboard. |
| Pairing | adotadas | `/api/pairing` lista pedidos e acessos. As rotas `/approve`, `/revoke` e `/clear-pending` tratam os vínculos. | Sessão do Dashboard. |
| Webhooks | não integrar | Administração de saídas para serviços externos. | Risco de exfiltração e efeitos externos. |
| Backup, import e export | não integrar | Movimentam dados e estado operacional. | Risco alto de integridade e vazamento. |
| Uso e busca | adotadas | `GET /api/analytics/usage` e `GET /api/sessions/search`. | Sessão do Dashboard. |
| Push móvel | adotada com plugin | `/api/plugins/mobile-push/devices` para cadastro e revogação do dispositivo. | Sessão do Dashboard e plugin mobile-push ativo. |

## Divergência resolvida

O inventário de providers não usa mais um `Dio` separado em `:3000`.
[`HttpHermesRepository`](../../lib/data/http/http_hermes_repository.dart) chama
`/api/model/options` na mesma API Server autenticada do pareamento. A sessão do
Dashboard continua separada e serve somente às operações adotadas acima.

## Chat e voz após o merge da Webapp

Referência local do Agent em `67ee613dc3`. O socket anuncia
`gateway.ready.session_authority`. O app usa esse sinal para escolher o
contrato da sessão.

| Fluxo | Contrato usado pelo mobile | Fonte no Agent |
| --- | --- | --- |
| Retomar e enviar | `session.resume {session_id}`, `prompt.submit {session_id, input_id, text}`, replay por `last_sequence` e `replay_epoch`. | `gateway/session_controls.py`, `tui_gateway/contracts/canonical_sessions.py` |
| Orientar e parar | `session.steer` e `session.interrupt` recebem `session_id` e `execution_generation`. A orientação inclui `text`. | `gateway/session_busy_controls.py`, `tui_gateway/contracts/canonical_sessions.py` |
| Orientar pela Runs API | `POST /v1/runs/{run_id}/steer {text}` quando `/v1/capabilities` anuncia `run_steer`. `accepted: true` confirma a orientação e HTTP 409 indica recusa. | `gateway/platforms/api_server.py`, `gateway/platforms/api_server_runs.py` |
| Enfileirar | `prompt.submit {session_id, input_id, text, queued: true}` registra a mensagem na fila do servidor. `session.info.pending` atualiza a fila, `session.resume.pending` a restaura e `message.start.admission_id` identifica o próximo turno. | `gateway/session_controls.py`, `gateway/session_authority.py`, `tui_gateway/contracts/canonical_sessions.py` |
| Aprovar pedido da execução | `approval.request` ou `prompts` no snapshot. `approval.respond {session_id, prompt_id, execution_generation, choice}`. `approval.settled` fecha o cartão correspondente. | `gateway/session_pending_controls.py`, `tui_gateway/contracts/canonical_sessions.py` |
| Responder pergunta da execução | `clarify.request` ou `prompts` no snapshot. `clarify.respond {session_id, prompt_id, execution_generation, answer}`. `clarify.settled` fecha o cartão correspondente. | `gateway/session_pending_controls.py`, `tui_gateway/contracts/canonical.py` |
| Responder perguntas em lote | Server request `clarify` ao vivo ou em `open_requests`. `clarify.lock {request_id, question_id, answer}` por pergunta. Se o método retornar `-32601`, as respostas ficam no cartão até o envio do lote no envelope original. | `gateway/session_clarify_batch.py`, `gateway/session_clarify_lock.py`, `tui_gateway/contracts/server_requests.py` |
| Responder pela Runs API | `POST /v1/runs/{run_id}/approval` ou `POST /v1/runs/{run_id}/clarify`. Pedidos vinculados à execução enviam `request_id`, `execution_generation` e `choice` ou `answer`. | `gateway/platforms/api_server_runs.py`, `gateway/platforms/api_server_authority_runs.py` |
| Ouvir resposta | `POST /api/audio/speak {text}`. No fallback, `POST /api/webapp/socket-ticket?socket=speak-stream`, seguido por `WS /api/audio/speak-stream` e conversão de PCM em WAV para o player. | `hermes_cli/web_routers/audio.py`, `hermes_cli/web_routers/webapp.py` |
| Histórico, arquivos e comandos | `session.history` na sessão ativa, `GET /api/sessions/{id}/messages` para histórico salvo, `file.attach` para envio, `GET /api/media` e `GET /api/files/download` para leitura. Comandos usam `commands.catalog`, `complete.slash`, `slash.exec` e `command.dispatch`. | `gateway/session_tui_ops.py`, `gateway/session_controls.py`, `gateway/session_ancillary.py`, `hermes_cli/web_routers/sessions.py`, `hermes_cli/web_routers/files.py` |

As respostas de múltipla escolha vão como uma lista JSON codificada em string.
Os pedidos legados de aprovação que chegam como server request usam o id do
envelope para devolver `{choice, all: false}`.
