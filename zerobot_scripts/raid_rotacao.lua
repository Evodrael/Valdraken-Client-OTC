-- ROTACAO DE RAIDS (instancia privada) - Valdraken, 11/12/2026
--
-- Comece PARADO NO TEMPLO DE THAZORAN, com o Raid Teleport Scroll e as chaves na mochila,
-- e a cura do ValdrakenBot ligada. O script:
--   1. pede a lista de raids ao servidor (sem abrir a janela de Raids);
--   2. entra na instancia privada do boss da vez:
--        - direto pela janela, se o servidor deixa entrar de longe;
--        - senao: "viajar" ate a raid, usa a estatua e "entrar - instancia privada";
--   3. ataca o boss pelo nome; quando ele morre o servidor manda para o templo
--      (se o templo mandar o personagem para a sala de espera, ele continua de la);
--   4. repete ate o limite do dia daquele boss (o "N/M hoje" que o servidor manda; 3 se nao vier)
--      e passa para o proximo, ate o fim da lista. Magma Bubble (alavanca, sem estatua) fica de fora.
-- Se o servidor recusar a entrada (limite do dia, sem chave, sem nivel), pula para o proximo boss.
-- Se sair da instancia sem ter visto o boss morrer, PARA (pode ter sido morte ou outra coisa).
--
-- Atalhos:
--   Ctrl+Shift+E  com o mouse em cima de uma estatua de raid: grava a posicao dela
--                 (so precisa no modo estatua, uma vez por raid; fica no raid_rotacao_estatuas.json)
--   Ctrl+Shift+P  pausa / continua
--
-- Para mudar alguma coisa, salve uma copia com outro nome: o launcher devolve este arquivo ao original.
--
-- Precisa do client com Game.raidSend / Game.getRaidData / evento RAID_DATA (OTC 15.30.85 em diante).

local KILLS_POR_BOSS  = 3       -- instancia privada: 3 por dia
local TICK            = 500     -- ms
local ESPERA_JANELA   = 6000    -- ms esperando o JSON depois de usar o scroll
local ESPERA_TELEPORT = 10000   -- ms esperando o teleporte depois de viajar/entrar
local TEMPO_MAX_LUTA  = 20 * 60 * 1000
local ESPERA_COMBATE  = 10000   -- ms ate tentar de novo quando o servidor recusa por combate
local MAX_COMBATE     = 12      -- tentativas por combate, por entrada
local MAX_FALHAS      = 3       -- tentativas quando nao entrou e nenhum motivo conhecido chegou
local ARQ_ESTATUAS    = 'raid_rotacao_estatuas.json'

-- Para pular algum boss, ponha o nome (minusculo) aqui: PULAR = { ['nome do boss'] = true }
local PULAR = {}

-- ---------------------------------------------------------------------------
local function agora() return os.time() * 1000 end   -- relogio de parede (os.clock e tempo de CPU)

if Game.raidSend == nil or Game.getRaidData == nil or Game.Events.RAID_DATA == nil then
  print('ERRO   este client nao tem Game.raidSend/RAID_DATA. Atualize o OTC.')
  return
end

local function pos() return Player.getPosition() end
local function dist(a, b)
  if a == nil or b == nil or a.z ~= b.z then return 9999 end
  return math.max(math.abs(a.x - b.x), math.abs(a.y - b.y))
end

-- estatuas gravadas: { {x=,y=,z=}, ... }
local estatuas = {}
local function carregarEstatuas()
  local f = io.open(ARQ_ESTATUAS, 'r')
  if f then
    local ok, t = pcall(JSON.decode, f:read('*a') or '')
    f:close()
    if ok and type(t) == 'table' then estatuas = t end
  end
end
local function salvarEstatuas()
  local f = io.open(ARQ_ESTATUAS, 'w')
  if f then f:write(JSON.encode(estatuas)); f:close() end
end
carregarEstatuas()

-- ---------------------------------------------------------------------------
-- estado
local estado, desde = 'INICIO', agora()
local pausado = false
local fila = nil            -- { {ri=, bi=, boss=, raid=} }
local atual = 1
local kills = {}            -- [ri..':'..bi] = n
local ultimoJson, jsonEm = nil, 0
local msgs = {}             -- mensagens do servidor desde a ultima mudanca de estado
local jaMorreu = false      -- o servidor avisou "foi derrotado" nesta luta
local luta = nil            -- { id=, visto=, hp=, inicio= }
local tentativasCombate = 0
local falhas = 0
local viaEstatua = false
local origemTeleporte = nil
local usosEstatua = 0
local ultimoAtaque = 0

local function mudar(novo)
  estado, desde = novo, agora()
  msgs = {}
end

local function chave(item) return item.ri .. ':' .. item.bi end

local function parar(motivo)
  print('PAROU   ' .. motivo)
  local t = Timer.new('raid_rotacao')
  if t then t:stop() end
  mudar('PARADO')
end

Game.registerEvent(Game.Events.RAID_DATA, function(d)
  ultimoJson, jsonEm = d, agora()
end)

Game.registerEvent(Game.Events.TEXT_MESSAGE, function(m)
  if m and m.text and m.text ~= '' then
    table.insert(msgs, m.text)
    if #msgs > 40 then table.remove(msgs, 1) end
    if estado == 'LUTANDO' and m.text:lower():find('foi derrotado', 1, true) then jaMorreu = true end
  end
end)

-- ---------------------------------------------------------------------------
-- leitura do JSON
local function montarFila(d)
  local lista = {}
  for ri, r in ipairs(d.r or {}) do
    local temChave = (r.chn == nil or r.chn == '') or (tonumber(r.cq) or 0) > 0
    for bi, b in ipairs(r.b or {}) do
      local nome = tostring(b.n or '')
      local temInstancia = b.ins ~= nil and b.ins ~= ''
      if temInstancia and r.k ~= 'magma' and not PULAR[nome:lower()] then
        if not r.ok then
          print('pula   ' .. tostring(r.n) .. ' / ' .. nome .. ': ' .. tostring(r.tr or 'sem acesso'))
        elseif not temChave then
          print('pula   ' .. tostring(r.n) .. ' / ' .. nome .. ': sem ' .. tostring(r.chn))
        else
          table.insert(lista, { ri = ri, bi = bi, boss = nome, raid = tostring(r.n or '') })
        end
      end
    end
  end
  return lista
end

-- contador oficial do servidor: b.ins = "N/M hoje - L/T livres"
local function usadasHoje(d, item)
  local r = d and d.r and d.r[item.ri]
  local b = r and r.b and r.b[item.bi]
  local usadas, limite = tostring(b and b.ins or ''):match('(%d+)/(%d+) hoje')
  return tonumber(usadas), tonumber(limite)
end

local function linhaRemota(d, item)
  for _, x in ipairs(d.x or {}) do
    if tonumber(x.r) == item.ri and tonumber(x.b) == item.bi and x.t == 'instancia'
      and tonumber(x.aid) and tonumber(x.n) then
      return tonumber(x.aid), tonumber(x.n)
    end
  end
  return nil
end

local function linhaEstatua(d, item)
  for n, e in ipairs(d.e or {}) do
    if tonumber(e.r) == item.ri and tonumber(e.b) == item.bi and e.t == 'instancia' then
      return tonumber(d.aid), n
    end
  end
  return nil
end

local function estatuaPerto()
  local p, melhor, md = pos(), nil, 13
  for _, e in ipairs(estatuas) do
    local dd = dist(p, e)
    if dd < md then melhor, md = e, dd end
  end
  return melhor
end

local function acharBoss(nome)
  nome = nome:lower()
  for _, id in ipairs(Map.getCreatureIds(true, false) or {}) do
    local c = Creature.new(id)
    local nc = c and tostring(c:getName() or ''):lower() or ''
    if c and c:getType() ~= 0 and nc ~= '' and (nc == nome or nc:find(nome, 1, true) or nome:find(nc, 1, true)) then
      return c
    end
  end
  return nil
end

-- Por que o servidor recusou a entrada? Olha TODAS as mensagens desde o pedido: outra mensagem
-- qualquer (bonus, pocao, loot) pode chegar depois da recusa.
local function recusa()
  for i = #msgs, 1, -1 do
    local low = msgs[i]:lower()
    if low:find('em combate', 1, true) or low:find('pz lock', 1, true) or low:find('batalha', 1, true) then
      return 'combate', msgs[i]
    end
    if low:find('voce precisa', 1, true) or low:find('precisa do nivel', 1, true) or low:find('falta o acesso', 1, true)
      or low:find('ja fez a instancia', 1, true) or low:find('ja resetou', 1, true) or low:find('ja esta na instancia', 1, true)
      or low:find('voce esta na instancia', 1, true) or low:find('estao ocupadas', 1, true) or low:find('esta indisponivel', 1, true)
      or low:find('avise a equipe', 1, true) then
      return 'final', msgs[i]
    end
  end
  return nil, msgs[#msgs]
end

-- Pede os dados sem abrir a janela. O servidor aceita 1 pedido por segundo: se recusar, o tick repete.
local pedidoEm = nil
local function pedirLista()
  ultimoJson, pedidoEm = nil, nil
end
local function listaPronta()
  if pedidoEm == nil then
    if Game.raidSend('atualizar') then pedidoEm = agora() end
    return false
  end
  return ultimoJson ~= nil
end

local function proximoBoss(motivo)
  if motivo then print(motivo) end
  atual = atual + 1
  tentativasCombate, falhas = 0, 0
  mudar('PROXIMO')
end

-- ---------------------------------------------------------------------------
local function tick()
  if pausado or estado == 'PARADO' or not Client.isConnected() then return end
  local t = agora() - desde

  if estado == 'INICIO' then
    print('Pedindo a lista de raids...')
    pedirLista()
    mudar('LISTA')

  elseif estado == 'LISTA' then
    if listaPronta() then
      if not ultimoJson.sc then return parar('sem o Raid Teleport Scroll na mochila.') end
      fila = montarFila(ultimoJson)
      if #fila == 0 then return parar('nenhum boss com instancia privada liberado.') end
      print(#fila .. ' bosses na fila:')
      for i, it in ipairs(fila) do print(string.format('  %d. %s - %s', i, it.raid, it.boss)) end
      atual = 1
      mudar('PROXIMO')
    elseif t > ESPERA_JANELA then
      parar('a lista de raids nao chegou.')
    end

  elseif estado == 'PROXIMO' then
    local item = fila[atual]
    if item == nil then
      print('FIM   rotacao completa:')
      for _, it in ipairs(fila) do
        print(string.format('  %s - %s: %d/%d', it.raid, it.boss, kills[chave(it)] or 0, KILLS_POR_BOSS))
      end
      return parar('terminou.')
    end
    if (kills[chave(item)] or 0) >= KILLS_POR_BOSS then
      return proximoBoss()
    end
    print(string.format('>> %s - %s (%d/%d)', item.raid, item.boss, (kills[chave(item)] or 0) + 1, KILLS_POR_BOSS))
    pedirLista()
    mudar('ESCOLHER')

  elseif estado == 'ESCOLHER' then
    local item = fila[atual]
    if listaPronta() then
      local usadas, limite = usadasHoje(ultimoJson, item)
      if usadas and limite and usadas >= limite then
        kills[chave(item)] = math.max(kills[chave(item)] or 0, KILLS_POR_BOSS)
        return proximoBoss(string.format('   %s: %d/%d hoje, limite do dia. Proximo boss.', item.boss, usadas, limite))
      end
      local aid, n = linhaRemota(ultimoJson, item)
      origemTeleporte = pos()
      viaEstatua = aid == nil
      if aid then
        if Game.raidSend('entrar:' .. aid .. ':' .. n) then mudar('ENTRANDO') end
      elseif Game.raidSend('viajar:' .. item.ri) then
        mudar('VIAJANDO')
      end
    elseif t > ESPERA_JANELA then
      parar('a lista de raids nao chegou.')
    end

  elseif estado == 'VIAJANDO' then
    if dist(pos(), origemTeleporte) > 30 then
      usosEstatua = 0
      ultimoJson = nil
      mudar('ESTATUA')
    elseif t > ESPERA_TELEPORT then
      proximoBoss('nao viajou (' .. tostring(msgs[#msgs] or 'sem resposta') .. '). Proximo boss.')
    end

  elseif estado == 'ESTATUA' then
    local item = fila[atual]
    if ultimoJson and ultimoJson.o == 'estatua' then
      local aid, n = linhaEstatua(ultimoJson, item)
      if not aid then
        return proximoBoss('a estatua desta raid nao tem instancia para ' .. item.boss .. '. Proximo boss.')
      end
      origemTeleporte = pos()
      Game.raidSend('entrar:' .. aid .. ':' .. n)
      return mudar('ENTRANDO')
    end
    local e = estatuaPerto()
    if e == nil then
      if usosEstatua == 0 then
        print('AVISO   nao conheco a estatua desta raid. Passe o mouse nela e aperte Ctrl+Shift+E')
        print('        (ou use a estatua voce mesmo uma vez; o script continua sozinho).')
        usosEstatua = 1
      end
      return
    end
    if t > usosEstatua * 3000 then
      if usosEstatua >= 6 then
        return parar('a estatua nao abriu a janela depois de 5 tentativas.')
      end
      usosEstatua = usosEstatua + 1
      Game.useItemFromGround(e.x, e.y, e.z)
    end

  elseif estado == 'ENTRANDO' then
    if dist(pos(), origemTeleporte) > 30 then
      luta = { id = nil, visto = false, hp = 100, inicio = agora(), arena = pos() }
      jaMorreu = false
      tentativasCombate, falhas = 0, 0
      return mudar('LUTANDO')
    end
    local tipo, texto = recusa()
    if tipo == 'final' then
      return proximoBoss('nao entrou (' .. texto .. '). Proximo boss.')
    elseif tipo == 'combate' then
      tentativasCombate = tentativasCombate + 1
      if tentativasCombate > MAX_COMBATE then
        return proximoBoss('o combate nao saiu. Proximo boss.')
      end
      print(string.format('em combate; tento de novo em %d s (%d/%d)', ESPERA_COMBATE / 1000, tentativasCombate, MAX_COMBATE))
      return mudar(viaEstatua and 'ESTATUA' or 'PROXIMO_ESPERA')
    elseif t > ESPERA_TELEPORT then
      falhas = falhas + 1
      local motivo = tostring(texto or 'sem resposta')
      if falhas >= MAX_FALHAS then
        return proximoBoss('nao entrou ' .. falhas .. ' vezes (ultima mensagem: ' .. motivo .. '). Proximo boss.')
      end
      print('nao entrou (ultima mensagem: ' .. motivo .. '). Tento de novo.')
      mudar(viaEstatua and 'ESTATUA' or 'PROXIMO')
    end

  elseif estado == 'PROXIMO_ESPERA' then
    if t > ESPERA_COMBATE then mudar('PROXIMO') end

  elseif estado == 'LUTANDO' then
    local item = fila[atual]
    if dist(pos(), luta.arena) > 30 then
      if jaMorreu or (luta.visto and luta.hp <= 25) then
        kills[chave(item)] = (kills[chave(item)] or 0) + 1
        print(string.format('   %s morto (%d/%d)', item.boss, kills[chave(item)], KILLS_POR_BOSS))
        return mudar('PROXIMO_ESPERA_CURTA')
      end
      return parar('saiu da instancia sem o boss morrer (vida vista: ' .. luta.hp .. '%). Confira o personagem.')
    end
    local boss = acharBoss(item.boss)
    if boss then
      luta.visto = true
      luta.id = boss:getId()
      luta.hp = boss:getHealthPercent() or luta.hp
      if Player.getTargetId() ~= luta.id and agora() - ultimoAtaque > 1000 then
        ultimoAtaque = agora()
        Game.attack(luta.id)
      end
    elseif luta.visto and luta.id then
      luta.hp = math.min(luta.hp, 0)   -- sumiu da tela depois de visto: morreu (o teleporte vem em seguida)
    end
    if agora() - luta.inicio > TEMPO_MAX_LUTA then
      parar('20 minutos na instancia sem terminar.')
    end

  elseif estado == 'PROXIMO_ESPERA_CURTA' then
    if t > 3000 then mudar('PROXIMO') end
  end
end

Timer.new('raid_rotacao', tick, TICK, true)

-- ---------------------------------------------------------------------------
local function key(combo)
  local ok, mods, code = HotkeyManager.parseKeyCombination(combo)
  return ok and { mods = mods, code = code } or nil
end
local K_ESTATUA, K_PAUSA = key('ctrl+shift+e'), key('ctrl+shift+p')

Game.registerEvent(Game.Events.HOTKEY_SHORTCUT_PRESS, function(code, mods)
  if K_ESTATUA and code == K_ESTATUA.code and mods == K_ESTATUA.mods then
    local c = Client.getCursorMapPosition()
    if c then
      for _, e in ipairs(estatuas) do
        if e.x == c.x and e.y == c.y and e.z == c.z then
          print('estatua ja gravada.'); return
        end
      end
      table.insert(estatuas, { x = c.x, y = c.y, z = c.z })
      salvarEstatuas()
      print(string.format('estatua gravada em %d,%d,%d (%d no total)', c.x, c.y, c.z, #estatuas))
    end
  elseif K_PAUSA and code == K_PAUSA.code and mods == K_PAUSA.mods then
    pausado = not pausado
    print(pausado and 'PAUSADO' or 'continuando')
    if not pausado then desde = agora() end
  end
end)

print('ROTACAO DE RAIDS ligada. Ctrl+Shift+P pausa. ' .. #estatuas .. ' estatuas gravadas.')
