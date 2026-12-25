--!nonstrict
-- noctalia.http wrappers shared by the lyrics sources.

-- noctalia.http returns false when the host refuses the request — there are only
-- kMaxAsyncHttpPerHost (8) in-flight slots per plugin, and a superseded fetch's
-- request keeps its slot until curl's 30s timeout fires, so skipping through an
-- album can exhaust them. A refused request never calls back, which would stall
-- the fetch until the watchdog trips; synthesize a failure so the chain advances
-- through the same path a real HTTP error takes.
local function httpSend(request, callback)
  if noctalia.http(request, callback) then
    return
  end
  callback({ ok = false, status = 0, body = "" })
end

local function httpGet(url, headers, callback)
  httpSend({
    url = url,
    method = "GET",
    headers = headers,
  }, callback)
end

local function httpPost(url, body, headers, callback)
  httpSend({
    url = url,
    method = "POST",
    body = body,
    headers = headers,
  }, callback)
end

-- Guard every http callback: the body is attacker-shaped JSON and `res` may be
-- the synthetic failure above.
local function httpOk(res)
  return type(res) == "table"
    and res.ok == true
    and type(res.status) == "number"
    and res.status >= 200
    and res.status < 300
end

local function httpBody(res)
  if type(res) ~= "table" then
    return ""
  end
  return tostring(res.body or "")
end

return {
  httpGet = httpGet,
  httpPost = httpPost,
  httpOk = httpOk,
  httpBody = httpBody,
}
