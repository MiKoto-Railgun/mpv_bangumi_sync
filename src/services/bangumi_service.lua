local utils = require "src.utils"
local db = require "src.db"
local bangumi_api = require "src.bangumi_api"
local config = require "src.config"
local storage_gate = require "src.core.storage_gate"

local M = {}

local pending_episode_ids = {}
-- [storage_key][subject_id] = runner
-- runner.active 为 true 时，同一 storage_key + subject_id 同时最多只有一个批量请求在途。
-- runner.waiters 保存请求在途期间新到的 flush 触发，待当前批次结束后再合并处理。
local subject_runners = {}

local function is_auto_complete_enabled()
  return config.options and config.options.enable_auto_complete == true
end

local function response_succeeded(res)
  local code = res and tonumber(res.status_code) or 0
  return code ~= nil and code >= 200 and code < 300 and res.detached ~= true
end

local function get_subject_eps(subject)
  local eps = type(subject) == "table" and tonumber(subject.eps) or nil
  if eps and eps > 0 and eps < math.huge and eps == math.floor(eps) then
    return eps
  end
  return nil
end

-- 全部正片已看（进度满，如 12/12）后自动将番剧标为"看过"。
-- 与本次同步的是哪一集无关；防重提交依赖 collection 状态守卫。
local function maybe_complete_subject(subject_id, collection_status, subject_eps, callback)
    local done = function(ok) callback(ok == true) end
    if not is_auto_complete_enabled() then
        done(false)
        return
    end
    local eps_count  -- ← 先声明，修复 with_eps 闭包引用全局的作用域 bug
    local function with_collection(cs, seps)
        if tonumber(cs) == 2 then
            done(false)
            return
        end
        local function with_eps(total_eps)
            -- 目录总话数与正片列表不一致（连载中、列表未收录全部话数）时放弃，防止提前完结
            if total_eps ~= nil and total_eps ~= eps_count then
                done(false)
                return
            end
            bangumi_api.update_user_collection_status(subject_id, 2, function(updated)
                if not response_succeeded(updated) then
                    mp.msg.warn("单集已同步，但番剧自动标记看过失败: " .. tostring(subject_id))
                    done(false)
                    return
                end
                mp.msg.info("番剧全部正片已看，条目状态更新为看过: " .. tostring(subject_id))
                done(true)
            end)
        end
        if seps ~= nil then
            with_eps(seps)
            return
        end
        bangumi_api.get_subject(subject_id, function(subject)
            if not response_succeeded(subject) then
                done(false)
                return
            end
            with_eps(get_subject_eps(subject.body))
        end)
    end
    local function check_eps(res)
        local body = res and res.body
        if not response_succeeded(res) or type(body) ~= "table" or type(body.data) ~= "table" then
            mp.msg.warn("无法检查番剧是否全部看过: " .. tostring(subject_id))
            done(false)
            return
        end
        local episodes = body.data
        if #episodes == 0 or tonumber(body.total) ~= #episodes then
            done(false)
            return
        end
        local seen, all_watched = {}, true
        for _, item in ipairs(episodes) do
            local episode = item.episode
            local id = episode and tonumber(episode.id)
            local sort = episode and tonumber(episode.sort)
            if tonumber(item.type) ~= 2 or not id or seen[id] or not sort or tonumber(episode.type) ~= 0 then
                all_watched = false
                break
            end
            seen[id] = true
        end
        if not all_watched then
            done(false)
            return
        end
        eps_count = #episodes
        if collection_status ~= nil then
            with_collection(collection_status, subject_eps)
            return
        end
        bangumi_api.get_user_collection(subject_id, function(collection)
            if not response_succeeded(collection) or type(collection.body) ~= "table" then
                done(false)
                return
            end
            with_collection(tonumber(collection.body.type), get_subject_eps(collection.body.subject))
        end)
    end
    bangumi_api.get_user_episodes(subject_id, nil, check_eps)
end

local function is_auto_mark_enabled(opts)
  opts = opts or {}
  if opts.auto_mark_enabled ~= nil then
    return opts.auto_mark_enabled == true
  end
  local config_opts = config and config.options or {}
  return config_opts.enable_auto_mark ~= false
end

local function normalize_batch_threshold(value, default_value)
  local threshold = tonumber(value)
  if threshold == nil then
    threshold = default_value or 0
  end
  if threshold < 0 then
    threshold = 0
  end
  return math.floor(threshold)
end

local function resolve_storage_config(opts)
  opts = opts or {}
  if opts.storage and opts.storage.key then
    return opts.storage
  end
  local file_path = mp.get_property("path")
  if file_path then
    file_path = mp.command_native({"normalize-path", file_path})
  end
  return storage_gate.resolve_storage(file_path) or {
    key = "storage1",
    batch_sync_threshold = 1,
  }
end

local function get_storage_threshold(storage_config)
  return normalize_batch_threshold(storage_config and storage_config.batch_sync_threshold, 1)
end

local function get_pending_subject_set(storage_key, subject_id)
  local group = pending_episode_ids[storage_key]
  if not group then
    group = {}
    pending_episode_ids[storage_key] = group
  end
  local set = group[subject_id]
  if not set then
    set = {}
    group[subject_id] = set
  end
  return set
end

local function count_pending(set)
  local count = 0
  for _ in pairs(set or {}) do
    count = count + 1
  end
  return count
end

local function cleanup_empty_pending()
  for storage_key, subjects in pairs(pending_episode_ids) do
    for subject_id, set in pairs(subjects) do
      if not next(set) then subjects[subject_id] = nil end
    end
    if not next(subjects) then pending_episode_ids[storage_key] = nil end
  end
end

local function sorted_pending_ids(set)
  local ids = {}
  for episode_id in pairs(set or {}) do ids[#ids + 1] = episode_id end
  table.sort(ids)
  return ids
end

local function round_options(triggers, subject_id)
  local detach = false
  local collection_status, subject_eps
  for _, trigger in ipairs(triggers) do
    local opts = trigger.opts or {}
    if opts.detach == true then detach = true end
    if collection_status == nil and subject_eps == nil
        and (opts.collection_status ~= nil or opts.subject_eps ~= nil)
        and (opts.subject_id == nil or tonumber(opts.subject_id) == tonumber(subject_id)) then
      collection_status, subject_eps = opts.collection_status, opts.subject_eps
    end
  end
  if is_auto_complete_enabled() then detach = false end
  return detach, collection_status, subject_eps
end

-- 同一番剧的批量请求串行化：一次只发一个 PATCH；成功时仅移除本次发送的 episode id，
-- 在途期间又入队的集数保留到下一轮，避免整组清空造成丢集数或重复提交。
local function start_subject_round(storage_key, subject_id, runner, triggers)
  local subjects = pending_episode_ids[storage_key]
  local set = subjects and subjects[subject_id]
  local ids = sorted_pending_ids(set)

  local detach, collection_status, subject_eps = round_options(triggers, subject_id)

  local finalized = false
  local function finish_round(result)
    if finalized then return end
    finalized = true
    -- 先通知本轮回调；期间新入队的 flush 只会追加到 runner.waiters，不会另起并发请求。
    local current_triggers = triggers
    while true do
      for _, trigger in ipairs(current_triggers) do trigger.callback(result) end
      local waiters = runner.waiters
      runner.waiters = {}
      if #waiters == 0 then break end
      local pending_set = pending_episode_ids[storage_key]
        and pending_episode_ids[storage_key][subject_id]
      if pending_set and next(pending_set) then
        start_subject_round(storage_key, subject_id, runner, waiters)
        return
      end
      -- 请求在途期间没有新集数：等待中的调用直接复用本轮结果。
      current_triggers = waiters
    end
    runner.active = false
    local group = subject_runners[storage_key]
    if group and group[subject_id] == runner then
      group[subject_id] = nil
      if not next(group) then subject_runners[storage_key] = nil end
    end
    cleanup_empty_pending()
  end

  bangumi_api.update_episodes_status(subject_id, ids, 2, {
    detach = detach,
    callback = function(res)
      local detached_ok = res and res.detached == true
      local succeeded = detached_ok or response_succeeded(res)
      if succeeded then
        local pending_set = pending_episode_ids[storage_key]
          and pending_episode_ids[storage_key][subject_id]
        if pending_set then
          -- 只移除本次请求真正提交的 id；回调在途期间新入队的集数不受影响。
          for _, episode_id in ipairs(ids) do pending_set[episode_id] = nil end
        end
      else
        mp.msg.error("Batch update episode status failed:", storage_key, subject_id)
      end

      local result = {
        storage_key = storage_key,
        subject_id = subject_id,
        count = #ids,
        success = succeeded,
        detached = detached_ok,
        collection_completed = false,
      }
      if succeeded and not detached_ok then
        maybe_complete_subject(subject_id, collection_status, subject_eps, function(completed)
          result.collection_completed = completed == true
          finish_round(result)
        end)
      else
        finish_round(result)
      end
    end,
  })
end

local function enqueue_subject_trigger(storage_key, subject_id, opts, callback)
  local group = subject_runners[storage_key]
  if not group then
    group = {}
    subject_runners[storage_key] = group
  end
  local runner = group[subject_id]
  if not runner then
    runner = { active = false, waiters = {} }
    group[subject_id] = runner
  end
  local trigger = { opts = opts, callback = callback }
  if runner.active then
    runner.waiters[#runner.waiters + 1] = trigger
    return
  end
  runner.active = true
  start_subject_round(storage_key, subject_id, runner, { trigger })
end

local function queue_pending_episode(storage_config, subject_id, episode_id, opts, collection_status, subject_eps, callback)
    if not subject_id or not episode_id then callback({queued = false, queued_count = 0, threshold = 0}) return end
    local storage_key = (storage_config and storage_config.key) or "storage1"
    local threshold = get_storage_threshold(storage_config)
    local set = get_pending_subject_set(storage_key, subject_id)
    set[episode_id] = true
    local count = count_pending(set)
    if threshold > 0 and count >= threshold then
        M.flush_pending({
            storage_key = storage_key,
            subject_id = subject_id,
            auto_mark_enabled = opts and opts.auto_mark_enabled,
            collection_status = collection_status,
            subject_eps = subject_eps,
        }, function(results)
            local flushed, failed = false, false
            for _, result in ipairs(results or {}) do
                if result.success == true then
                    flushed = true
                else
                    failed = true
                end
            end
            callback({
                queued = true, queued_count = count, threshold = threshold,
                flushed = flushed, flush_failed = failed, flush_results = results,
                collection_completed = flushed and not failed and results[1].collection_completed == true,
            })
        end)
        return
    end
    callback({ queued = true, queued_count = count, threshold = threshold, deferred = true })
end

function M.flush_pending(opts, callback)
    opts = opts or {}
    local done = callback or function() end
    if not is_auto_mark_enabled(opts) and opts.force ~= true then done({}) return end
    local targets = {}
    for storage_key, subjects in pairs(pending_episode_ids) do
        if not opts.storage_key or opts.storage_key == storage_key then
            for subject_id, set in pairs(subjects) do
                if (not opts.subject_id or tonumber(opts.subject_id) == tonumber(subject_id))
                    and next(set) ~= nil then
                    targets[#targets + 1] = { storage_key = storage_key, subject_id = subject_id }
                end
            end
        end
    end
    cleanup_empty_pending()
    if #targets == 0 then done({}) return end

    local results, remaining = {}, #targets
    local finished = false
    local function finish_flush()
        if finished then return end
        finished = true
        cleanup_empty_pending()
        done(results)
    end
    for _, target in ipairs(targets) do
        enqueue_subject_trigger(target.storage_key, target.subject_id, opts, function(result)
            if result then results[#results + 1] = result end
            remaining = remaining - 1
            if remaining == 0 then finish_flush() end
        end)
    end
end

-- 标记番剧收藏为在看：callback(result)；失败 result.error
function M.mark_bangumi_collection_watching(anime_info, callback)
    local info = anime_info or AnimeInfo
    if not info or not info.bgm_id then
        mp.msg.error("未匹配到Bangumi ID，更新条目失败")
        callback({error = utils.subprocess_err()}) return
    end
    local subject_id = info.bgm_id
    bangumi_api.get_user_collection(subject_id, function(res)
        if not res or not res.body then
            mp.msg.error("获取用户收藏失败")
            callback({error = utils.subprocess_err()}) return
        end
        local status = res.body.type
        local collection_status = response_succeeded(res) and tonumber(status) or nil
        local subject_eps = response_succeeded(res) and get_subject_eps(res.body.subject) or nil
        mp.msg.info("获取用户收藏状态:" .. res.status_code)
        local function respond(msg)
            callback({update_message = msg, collection_status = collection_status, subject_eps = subject_eps})
        end
        local function do_update(label)
            bangumi_api.update_user_collection(subject_id, 3, nil, function(update_res)
                if not response_succeeded(update_res) then
                    mp.msg.error("更新用户收藏失败")
                    callback({error = utils.subprocess_err()}) return
                end
                collection_status = 3
                respond("条目状态更新：" .. label .. " -> 在看")
            end)
        end
        if not status then
            if res.status_code == 404 then do_update("未看") else respond(nil) end
        else
            local update_from = ({"想看", nil, nil, "搁置", "抛弃"})[status]
            if update_from then do_update(update_from) else respond(nil) end
        end
    end)
end

-- 获取剧集列表：callback(result)
function M.prepare_episode_status_update(opts, callback)
    opts = opts or {}
    local subject_id = tonumber(opts.subject_id or (opts.anime_info and opts.anime_info.bgm_id))
    local status = tonumber(opts.status) or 2
    if not subject_id then
        mp.msg.error("缺少Bangumi条目ID，无法准备更新单集状态")
        callback(utils.subprocess_err()) return
    end
    local result = {}
    if status == 2 then
        M.mark_bangumi_collection_watching({bgm_id = subject_id}, function(collection_resp)
            if not collection_resp or collection_resp.error then
                mp.msg.error("收藏状态检测失败，停止更新单集状态")
                callback(utils.subprocess_err()) return
            end
            result.collection_update_message = collection_resp.update_message
            result.collection_updated = collection_resp.update_message ~= nil
            result.collection_status = collection_resp.collection_status
            result.subject_eps = collection_resp.subject_eps
            callback(result)
        end)
        return
    end
    if status == 0 then
        bangumi_api.get_user_collection(subject_id, function(check)
            if check and tonumber(check.status_code or 0) == 404 then
                result.uncollected = true
            elseif not check or tonumber(check.status_code or 0) >= 400 then
                mp.msg.error("收藏状态检测失败，停止更新单集状态")
                callback(utils.subprocess_err()) return
            end
            callback(result)
        end)
        return
    end
    callback(result)
end

-- 获取剧集：callback(result)
M.update_episode = function(opts, callback)
    opts = opts or {}
    local done = callback or function() end
    local batch = opts.batch == true
    local status = tonumber(opts.status) or 2
    if batch and not is_auto_mark_enabled(opts) then done({disabled = true, skipped = true}) return end
    local subject_id = tonumber(opts.subject_id or (opts.anime_info and opts.anime_info.bgm_id))
    local episode_id = tonumber(opts.episode_id)
    local storage_config = resolve_storage_config(opts)
    if not subject_id or not episode_id then
        mp.msg.error("缺少Bangumi条目或剧集ID，更新剧集失败") done(utils.subprocess_err()) return
    end
    M.prepare_episode_status_update({subject_id = subject_id, status = status}, function(collection_resp)
        if not collection_resp then done(utils.subprocess_err()) return end
        if collection_resp.uncollected then done({success = false, uncollected = true}) return end
        local function after_queue(queue_result)
            done({
                success = true,
                deferred = queue_result.deferred == true,
                flushed = queue_result.flushed == true,
                flush_failed = queue_result.flush_failed == true,
                queued_count = queue_result.queued_count,
                batch_sync_threshold = queue_result.threshold,
                storage_key = storage_config and storage_config.key,
                collection_completed = queue_result.collection_completed == true,
                collection_update_message = queue_result.collection_completed and "条目状态更新：看过"
                    or collection_resp.collection_update_message,
                collection_updated = queue_result.collection_completed == true or collection_resp.collection_updated == true,
            })
        end
        if batch and status == 2 then
            queue_pending_episode(storage_config, subject_id, episode_id, opts,
                collection_resp.collection_status, collection_resp.subject_eps, after_queue)
        else
            bangumi_api.update_episode_status(episode_id, status, function(update_res)
                if not response_succeeded(update_res) then
                    mp.msg.error("更新剧集状态失败: " .. tostring(episode_id))
                    done(utils.subprocess_err()) return
                end
                maybe_complete_subject(subject_id,
                    collection_resp.collection_status, collection_resp.subject_eps, function(completed)
                        after_queue({ queued = false, queued_count = 0,
                            threshold = get_storage_threshold(storage_config),
                            collection_completed = status == 2 and completed })
                    end)
            end)
        end
    end)
end

-- 打开URL
function M.open_url(url)
  local platform = mp.get_property_native("platform")
  local cmd
  if platform == "windows" then
    cmd = {"cmd", "/c", "start", "", url}
  elseif platform == "darwin" then
    cmd = {"open", url}
  else
    cmd = {"xdg-open", url}
  end

  return utils.subprocess_wrapper(cmd)
end

-- 搜索番剧

return M
