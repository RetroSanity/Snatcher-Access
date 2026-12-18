-- Snatcher Access, version 0.39
-- Screen reader support for Snatcher (USA, Sega CD) in BizHawk (Genesis Plus GX core).
-- Reads dialogue with speaker names, every command menu, the title/options/backup RAM
-- screens, and announces targets during shooting scenes with speech and positional sounds.
-- Read-only: the script never changes game memory or presses buttons for you.
--
-- Memory map (all in the "CD PRG RAM" domain, found by studying the game):
--   0x1E000          current scene text bank (plain ASCII, FF = end, F2 = new line,
--                    F6 = new page, EC/EE/F0 = button letter, F8-FE = colour codes)
--   0x97D0 (word)    offset of the message being shown, from 0x1E000
--   0x9746 (word)    text printer position (same base)
--   0x9740           text state; becomes 2 each time a new box of text starts printing
--   0x9744           speaker index (0 = none)
--   0x788D           1 while a command menu is on screen
--   0x9852/0x9853    menu capacity / item count, then word offsets of item names from 0x1E000
--   0x9710           menu cursor
--   0x78BA (word)    button layout 0-5 (Options > Controls)
--   0x78E9           shooting scene phase: 1 getting ready, 2 targets coming, 3-5 ending, 0 none
--   0x892D           life during shooting scenes
--   0x8400 + n*0x50  shooting object n (n = grid cell 0-8): +1 active, +0x24 state
--                    (high nibble 1 = enemy/Snatcher, 2 = civilian; low nibble 0-2 appearing,
--                    3-5 leaving, 7 destroyed)
--   0x7897/0x7899    system screen (0/2 backup RAM choice, 9/2 title, 0B options)

local A = {version = '0.40', frame = 0, hooks = {}}
local source = debug.getinfo(1, 'S').source:sub(2)
local folder = source:match('^(.*[/\\])')
if not folder then
	-- Some BizHawk versions run the script under the name "main", so the script's own path is
	-- unknown. BizHawk runs scripts from their own folder, so use the full current folder:
	-- prism.dll and the sound files need a full path to load.
	folder = './'
	pcall(function()
		luanet.load_assembly('mscorlib')
		local dir = luanet.import_type('System.IO.Directory').GetCurrentDirectory()
		if dir and dir ~= '' then folder = dir:gsub('[/\\]$', '') .. '\\' end
	end)
	source = folder .. 'snatcher-access.lua'
end
local D = 'CD PRG RAM'

local log = io.open(folder .. 'snatcher-speech.log', 'a')

-- snatcher-debug.log is rewritten every time the script starts. It records how speech was
-- set up and anything that went wrong, so a player with no speech can send it in.
local dbglog = io.open(folder .. 'snatcher-debug.log', 'w')
local function note(s)
	console.log(s)
	if dbglog then dbglog:write(os.date('%Y-%m-%d %H:%M:%S '), tostring(s), '\n'); dbglog:flush() end
end
note('Snatcher Access ' .. A.version .. ' starting from ' .. folder)
pcall(function() note('BizHawk ' .. tostring(client.getversion())) end)
note('luanet: ' .. tostring(luanet ~= nil) .. ', BizHawk speech module: ' .. tostring(speech ~= nil and speech.say ~= nil))
local last_said, last_message = '', ''

-- Speech ----------------------------------------------------------------------------------
-- 1. Prism (prism.dll), which talks to whichever screen reader is running (NVDA, JAWS,
--    Narrator, and others) or a Windows voice. Lua cannot load a DLL itself, so a tiny C#
--    bridge is compiled in memory by the .NET Framework that BizHawk runs on.
-- 2. BizHawk builds with their own speech module (speech.say).
-- 3. The Windows voice (SAPI) as a last resort.
local prism = nil
-- Turns an error from a .NET call into readable text, with the real exception inside it.
local function explain(err)
	local why = tostring(err)
	pcall(function()
		local e = err
		if e.InnerException then e = e.InnerException end
		e = e:GetBaseException()
		why = e:GetType().FullName .. ': ' .. tostring(e.Message)
	end)
	return why
end
local function find_prism()
	local dirs = {folder, folder .. '..\\Snatcher Access\\'}
	pcall(function()
		luanet.load_assembly('mscorlib')
		local AppDomain = luanet.import_type('System.AppDomain')
		dirs[#dirs + 1] = AppDomain.CurrentDomain.BaseDirectory
	end)
	for _, d in ipairs(dirs) do
		local f = io.open(d .. 'prism.dll', 'rb')
		if f then f:close(); return d .. 'prism.dll' end
	end
	return nil
end
local function start_prism()
	if not luanet or SNATCHER_NO_PRISM then return nil end
	local dll = find_prism()
	if not dll then note('Prism: prism.dll not found next to the script or in the BizHawk folder'); return nil end
	note('Prism: using ' .. dll)
	dll = dll:gsub('/', '\\')
	luanet.load_assembly('System')
	local code = [[
using System; using System.Runtime.InteropServices; using System.Text;
using System.Runtime.ExceptionServices; using System.Security;
public class SnatcherPrism2 {
	const string D = @"DLLPATH";
	[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr LoadLibraryW(string path);
	[DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr prism_init(IntPtr cfg);
	[DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr prism_registry_create_best(IntPtr ctx);
	[DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int prism_backend_speak(IntPtr b, byte[] text, [MarshalAs(UnmanagedType.I1)] bool interrupt);
	[DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern int prism_backend_stop(IntPtr b);
	[DllImport(D, CallingConvention = CallingConvention.Cdecl)] static extern IntPtr prism_backend_name(IntPtr b);
	static IntPtr ctx, backend;   // shared, so a restarted script finds the started speech again
	static string Describe(Exception e) {
		while (e.InnerException != null) e = e.InnerException;
		return e.GetType().FullName + ": " + e.Message;
	}
	// Returns the backend name, or text starting with ! saying what went wrong.
	[HandleProcessCorruptedStateExceptions, SecurityCritical]
	public string Start() {
		try {
			if (backend != IntPtr.Zero) return Name();
			if (LoadLibraryW(D) == IntPtr.Zero) {
				int err = Marshal.GetLastWin32Error();
				return "!Windows could not load " + D + " (Windows error " + err + ")";
			}
			ctx = prism_init(IntPtr.Zero);
			if (ctx == IntPtr.Zero) return "!prism_init returned nothing";
			backend = prism_registry_create_best(ctx);
			if (backend == IntPtr.Zero) return "!no screen reader or voice was found";
			return Name();
		} catch (Exception e) { return "!" + Describe(e); }
	}
	string Name() {
		IntPtr n = prism_backend_name(backend);
		return n == IntPtr.Zero ? "speech" : Marshal.PtrToStringAnsi(n);
	}
	// 0 = spoken. Anything else is an error; LastError then says what happened.
	static string lastError = "";
	public string LastError { get { return lastError; } }
	[HandleProcessCorruptedStateExceptions, SecurityCritical]
	static int SpeakText(string text, bool interrupt) {
		try {
			if (backend == IntPtr.Zero) { lastError = "Prism is not started"; return -1; }
			byte[] utf8 = Encoding.UTF8.GetBytes((text ?? "") + "\0");
			int r = prism_backend_speak(backend, utf8, interrupt);
			if (r != 0) lastError = "prism_backend_speak returned error " + r;
			return r;
		} catch (Exception e) { lastError = Describe(e); return -2; }
	}
	[HandleProcessCorruptedStateExceptions, SecurityCritical]
	static int StopNow() {
		try { return backend == IntPtr.Zero ? -1 : prism_backend_stop(backend); }
		catch (Exception e) { lastError = Describe(e); return -2; }
	}
	// With NVDA the text is handed to a background thread, so the game never waits while the
	// screen reader is busy. A new interrupting message drops anything still waiting.
	// These are shared, so a restarted script finds the same speech thread again.
	static bool Async = false;
	static readonly object gate = new object();
	static readonly System.Collections.Generic.List<object[]> queue = new System.Collections.Generic.List<object[]>();
	static System.Threading.Thread worker;
	static volatile int failed = 0;
	public string StartAsync() {
		if (backend == IntPtr.Zero) return "not started";
		if (worker != null) { Async = true; return "on a background thread"; }
		if (Name().IndexOf("nvda", StringComparison.OrdinalIgnoreCase) < 0) return "kept on the game thread for " + Name();
		worker = new System.Threading.Thread(Work);
		worker.IsBackground = true;
		worker.Name = "Snatcher speech";
		worker.Start();
		Async = true;
		return "on a background thread";
	}
	static void Work() {
		while (true) {
			object[] job;
			lock (gate) {
				while (queue.Count == 0) System.Threading.Monitor.Wait(gate);
				job = queue[0]; queue.RemoveAt(0);
			}
			int r = job[0] == null ? StopNow() : SpeakText((string)job[0], (bool)job[1]);
			if (r != 0 && r != -1) failed = r;
		}
	}
	static int Post(string text, bool interrupt) {
		int f = failed;
		if (f != 0) { failed = 0; return f; }
		lock (gate) {
			if (interrupt) queue.Clear();
			queue.Add(new object[] { text, interrupt });
			System.Threading.Monitor.Pulse(gate);
		}
		return 0;
	}
	// BizHawk's Lua bridge can fail to pass a string to a method it has called before, so the
	// script puts the text in this field and then calls a method with no arguments.
	public string Pending = "";
	public int SpeakNow() { return Async ? Post(Pending, true) : SpeakText(Pending, true); }
	public int SpeakQueued() { return Async ? Post(Pending, false) : SpeakText(Pending, false); }
	public int Stop() {
		if (!Async) return StopNow();
		lock (gate) { queue.Clear(); queue.Add(new object[] { null, false }); System.Threading.Monitor.Pulse(gate); }
		return 0;
	}
}]]
	code = code:gsub('DLLPATH', function() return dll end)
	-- BizHawk's Lua bridge can refuse a string passed to an object's method that a script has
	-- already called earlier in the same BizHawk session (a restarted script counts), so this
	-- only passes strings to static methods and properties.
	local Activator = luanet.import_type('System.Activator')
	local function bridge_type(asm)
		local found = nil
		pcall(function()
			local types = asm:GetTypes()
			for i = 0, types.Length - 1 do
				if tostring(types[i].Name) == 'SnatcherPrism2' then found = types[i] end
			end
		end)
		return found
	end
	-- Started earlier in this BizHawk session: the compiled bridge is still loaded.
	local btype = nil
	pcall(function()
		local AppDomain = luanet.import_type('System.AppDomain')
		local list = AppDomain.CurrentDomain:GetAssemblies()
		for i = 0, list.Length - 1 do
			local asm = list[i]
			local loc = 'x'
			pcall(function() loc = tostring(asm.Location) end)
			if loc == '' and not btype then btype = bridge_type(asm) end
		end
	end)
	if not btype then
		local Provider = luanet.import_type('Microsoft.CSharp.CSharpCodeProvider')
		local Params = luanet.import_type('System.CodeDom.Compiler.CompilerParameters')
		local Regex = luanet.import_type('System.Text.RegularExpressions.Regex')
		local params = Params()
		params.GenerateInMemory = true
		params.GenerateExecutable = false
		local sources = Regex.Split(code, '\\x01')   -- a one-item array holding the code
		local result = Provider():CompileAssemblyFromSource(params, sources)
		if result.Errors.HasErrors then
			local msg = '?'
			pcall(function() msg = tostring(result.Errors:get_Item(0)) end)
			note('Prism: bridge did not compile: ' .. msg)
			return nil
		end
		btype = bridge_type(result.CompiledAssembly)
	end
	-- Lua calls the bridge object's methods directly, so BizHawk converts the text and the
	-- true/false itself instead of going through reflection.
	local bridge = btype and Activator.CreateInstance(btype)
	if not bridge then note('Prism: the bridge could not be created'); return nil end
	local okStart, name = pcall(function() return bridge:Start() end)
	if not okStart then note('Prism: crashed while starting: ' .. explain(name)); return nil end
	name = name and tostring(name)
	if not name or name:sub(1, 1) == '!' then note('Prism: could not start: ' .. tostring(name and name:sub(2))); return nil end
	local okAsync, how = pcall(function() return bridge:StartAsync() end)
	note('Prism: speech ' .. (okAsync and tostring(how) or ('kept on the game thread (' .. explain(how) .. ')')))
	return {
		version = 2,
		name = name,
		say = function(text, interrupt)
			local ok, r = pcall(function()
				bridge.Pending = text
				if interrupt then return bridge:SpeakNow() else return bridge:SpeakQueued() end
			end)
			if not ok then return false, explain(r) end
			if tonumber(tostring(r)) ~= 0 then return false, tostring(bridge.LastError) end
			return true
		end,
		stop = function() bridge:Stop() end,
	}
end
if SNATCHER_PRISM and SNATCHER_PRISM.version == 2 then
	prism = SNATCHER_PRISM   -- already started before an automatic update restarted the script
else
	local ok, p = pcall(start_prism)
	if ok and p then prism = p; SNATCHER_PRISM = p; note('Prism: speaking through ' .. p.name)
	else
		if not ok then note('Prism: failed to start: ' .. tostring(p)) end
		-- An older version started speech earlier in this session: keep using it.
		if SNATCHER_PRISM then prism = SNATCHER_PRISM; note('Prism: using the speech started earlier in this session') end
	end
end

-- The Windows voice. BizHawk can only load System.Speech by its full name.
local sapi, sapiTried = nil, false
local function get_sapi()
	if sapi or sapiTried or not luanet then return sapi end
	sapiTried = true
	local ok, err = pcall(function()
		luanet.load_assembly('System.Speech, Version=4.0.0.0, Culture=neutral, PublicKeyToken=31bf3856ad364e35')
		local Synth = luanet.import_type('System.Speech.Synthesis.SpeechSynthesizer')
		sapi = Synth()
		sapi.Rate = 2
	end)
	if ok and sapi then note('Windows voice ready as a backup') else note('Windows voice unavailable: ' .. tostring(err)); sapi = nil end
	return sapi
end
if not prism and not (speech and speech.say) then get_sapi() end
local failures = 0
local function say(s, interrupt)
	if not s or s == '' then return end
	last_said = s
	-- Not copied to BizHawk's Lua console: it redraws all of its text for every line added, which
	-- gets slower the longer you play. snatcher-speech.log keeps everything that was said.
	if log then log:write(os.date('%H:%M:%S '), s, '\n'); log:flush() end
	if prism then
		local ok, spoke, why = pcall(prism.say, s, interrupt ~= false)
		if ok and spoke then return end
		failures = failures + 1
		if failures <= 5 then note('Prism could not speak (' .. tostring(ok and why or spoke) .. '); using a backup voice') end
		if failures >= 3 then prism = nil; note('Prism turned off after 3 failures; using the backup voice from now on') end
	end
	if speech and speech.say then
		if interrupt == false then speech.say(s, false) else speech.say(s) end
	elseif get_sapi() then
		pcall(function()
			if interrupt ~= false then sapi:SpeakAsyncCancelAll() end
			sapi:SpeakAsync(s)
		end)
	end
end
local function stop_speech()
	if prism then pcall(prism.stop) end
	if speech and speech.stop then speech.stop()
	elseif sapi then pcall(function() sapi:SpeakAsyncCancelAll() end) end
end

-- Memory helpers ----------------------------------------------------------------------
local function u8(a) return memory.read_u8(a, D) end
local function u16(a) return memory.read_u16_be(a, D) end

if emu.getsystemid() ~= 'GEN' then
	console.log('Snatcher Access: this is not a Genesis or Sega CD game. Nothing was loaded.')
	if speech and speech.say then speech.say('Snatcher access needs the Sega CD version of Snatcher. Nothing was loaded.') end
	return
end
local okDomain = pcall(memory.read_u8, 0, D)
if not okDomain then
	say('Snatcher access could not find the Sega CD program memory. Load Snatcher, USA, Sega CD, with the Genesis Plus GX core.')
	return
end
if not prism and not (speech and speech.say) and not sapi then
	note('NO SPEECH: Prism, BizHawk speech and the Windows voice are all unavailable.')
end

-- Automatic updates ---------------------------------------------------------------------
-- When the script starts it asks GitHub for the newest published release of Snatcher Access.
-- If that release is newer than this script, it downloads the files listed in that release's
-- manifest.txt, checks each file's size, replaces the old files and restarts itself.
-- Only published releases are installed, never work in progress. To turn updates off, put a
-- file called no-update.txt next to this script. Nothing is changed if anything goes wrong.
local REPO = 'RetroSanity/Snatcher-Access'
local function update_log(s)
	note('Update: ' .. s)
	if log then log:write(os.date('%H:%M:%S '), 'Update: ', s, '\n'); log:flush() end
end
local function http_get(url, binary)
	luanet.load_assembly('System')
	local ServicePointManager = luanet.import_type('System.Net.ServicePointManager')
	pcall(function() ServicePointManager.SecurityProtocol = luanet.enum(luanet.import_type('System.Net.SecurityProtocolType'), 3072) end)
	local WebClient = luanet.import_type('System.Net.WebClient')
	local wc = WebClient()
	wc.Headers:Add('User-Agent', 'Snatcher-Access-updater')
	local ok, data = pcall(function() if binary then return wc:DownloadData(url) else return wc:DownloadString(url) end end)
	pcall(function() wc:Dispose() end)
	if not ok then error(tostring(data)) end
	return data
end
local function newer(a, b) return (tonumber(a) or 0) > (tonumber(b) or 0) end
local function check_updates()
	if not luanet then return false end
	local f = io.open(folder .. 'no-update.txt', 'r')
	if f then f:close(); update_log('turned off by no-update.txt'); return false end
	local json = http_get('https://api.github.com/repos/' .. REPO .. '/releases/latest')
	local tag = json:match('"tag_name"%s*:%s*"([^"]+)"')
	if not tag then update_log('no release found'); return false end
	local latest = tag:gsub('^[vV]', '')
	if not newer(latest, A.version) then return false end
	say('Downloading Snatcher Access ' .. latest .. '.')
	local base = 'https://raw.githubusercontent.com/' .. REPO .. '/' .. tag .. '/'
	local manifest = http_get(base .. 'manifest.txt')
	local files = {}
	for size, path in manifest:gmatch('file%s+(%d+)%s+([^\r\n]+)') do
		if not path:find('%.%.') and not path:find('^[/\\]') then files[#files + 1] = {path = path, size = tonumber(size)} end
	end
	if #files == 0 then update_log('empty manifest'); say('The update could not be downloaded.'); return false end
	local Directory = luanet.import_type('System.IO.Directory')
	-- BizHawk hands a download back as a Lua string holding the file's bytes, so sizes are
	-- checked with # and the files are written with Lua's own file functions.
	local function size_of(data)
		if type(data) == 'string' then return #data end
		local n = nil
		pcall(function() n = data.Length end)
		return n
	end
	-- Download everything first; only replace files once every download is complete and correct.
	local staged = {}
	for _, item in ipairs(files) do
		local data = http_get(base .. item.path, true)
		local got = size_of(data)
		if got ~= item.size or type(data) ~= 'string' then
			update_log(item.path .. ' has the wrong size (' .. tostring(got) .. ' instead of ' .. item.size .. ')')
			say('The update could not be downloaded. Your current version is unchanged.')
			return false
		end
		local dest = folder .. item.path:gsub('/', '\\')
		staged[#staged + 1] = {dest = dest, data = data}
	end
	for _, s in ipairs(staged) do
		local dir = s.dest:match('^(.*)\\[^\\]*$')
		if dir then pcall(function() Directory.CreateDirectory(dir) end) end
		local f = io.open(s.dest .. '.new', 'wb')
		if not f then
			update_log('could not write ' .. s.dest)
			say('The update could not be saved. Your current version is unchanged.')
			for _, t in ipairs(staged) do os.remove(t.dest .. '.new') end
			return false
		end
		f:write(s.data); f:close()
	end
	for _, s in ipairs(staged) do
		os.remove(s.dest)
		if not os.rename(s.dest .. '.new', s.dest) then update_log('could not replace ' .. s.dest) end
	end
	update_log('updated from ' .. A.version .. ' to ' .. latest)
	say('Updated to Snatcher Access ' .. latest .. '. Restarting.')
	return true
end
if not SNATCHER_UPDATED then
	local ok, result = pcall(check_updates)
	if not ok then update_log('check failed: ' .. tostring(result))
	elseif result then
		SNATCHER_UPDATED = true
		if log then log:close(); log = nil end
		if sapi then pcall(function() sapi:Dispose() end); sapi = nil end
		return dofile(source)
	end
end

-- Sounds --------------------------------------------------------------------------------
A.beeps = true      -- positional target sounds
A.voice = true      -- spoken target positions
A.aim = true        -- aim assist: draw the blaster and point it at the oldest enemy
A.vol = {enemy = 100, civilian = 100, effects = 100}   -- mod sound volumes, in percent

-- Settings ------------------------------------------------------------------------------
-- Mod settings are kept in snatcher-settings.txt next to the script, one "name=value" a line.
local SETTINGS_FILE = folder .. 'snatcher-settings.txt'
local settings = {}
local function load_settings()
	local f = io.open(SETTINGS_FILE, 'r')
	if not f then return end
	for line in f:lines() do
		local k, v = line:match('^%s*([%w_%.]+)%s*=%s*(.-)%s*$')
		if k then settings[k] = v end
	end
	f:close()
end
local function save_settings()
	settings.aim = A.aim and 'on' or 'off'
	settings.voice = A.voice and 'on' or 'off'
	settings.beeps = A.beeps and 'on' or 'off'
	for k, v in pairs(A.vol) do settings['volume.' .. k] = tostring(v) end
	local keys = {}
	for k in pairs(settings) do keys[#keys + 1] = k end
	table.sort(keys)
	local f = io.open(SETTINGS_FILE, 'w')
	if not f then note('Could not save ' .. SETTINGS_FILE); return end
	f:write('# Snatcher Access settings. Change them in game from Mod Settings.\n')
	for _, k in ipairs(keys) do f:write(k, '=', settings[k], '\n') end
	f:close()
end
load_settings()
if settings.aim then A.aim = settings.aim ~= 'off' end
if settings.voice then A.voice = settings.voice ~= 'off' end
if settings.beeps then A.beeps = settings.beeps ~= 'off' end
for k in pairs(A.vol) do
	local v = tonumber(settings['volume.' .. k] or '')
	if v then A.vol[k] = math.max(0, math.min(100, math.floor(v / 10 + 0.5) * 10)) end
end

-- Sounds live next to the script, or in D:\Games\Pokemon\Snatcher Access\sounds when the
-- script is run from another folder (such as the Lua folder).
local function find_sounds()
	for _, dir in ipairs({folder .. 'sounds\\', folder .. '..\\Snatcher Access\\sounds\\',
			'D:\\Games\\Pokemon\\Snatcher Access\\sounds\\'}) do
		local f = io.open(dir .. 'enemy0.wav', 'rb')
		if f then f:close(); return dir end
	end
	return folder .. 'sounds\\'
end
local SOUNDS = find_sounds()
local CACHE = folder .. 'snatcher-sound-cache\\'

-- SoundPlayer has no volume control, so a quieter copy of a sound is written to the cache
-- folder with its 16-bit samples scaled down.
local function scaled_copy(name, vol)
	if vol >= 100 then return SOUNDS .. name end
	local out = CACHE .. name:gsub('%.wav$', '') .. '-' .. vol .. '.wav'
	local f = io.open(out, 'rb')
	if f then f:close(); return out end
	local src = io.open(SOUNDS .. name, 'rb')
	if not src then return SOUNDS .. name end
	local data = src:read('a'); src:close()
	local pos = 13   -- after "RIFF", size, "WAVE"
	while pos + 8 <= #data do
		local id, size = data:sub(pos, pos + 3), string.unpack('<I4', data, pos + 4)
		if id == 'data' then
			local first, last = pos + 8, math.min(pos + 7 + size, #data)
			local parts, k = {}, vol / 100
			for i = first, last - 1, 2 do
				local v = string.unpack('<i2', data, i)
				parts[#parts + 1] = string.pack('<i2', math.floor(v * k + 0.5))
			end
			pcall(function()
				luanet.load_assembly('mscorlib')
				luanet.import_type('System.IO.Directory').CreateDirectory(CACHE)
			end)
			local o = io.open(out, 'wb')
			if not o then return SOUNDS .. name end
			o:write(data:sub(1, first - 1), table.concat(parts), data:sub(last + 1))
			o:close()
			return out
		end
		pos = pos + 8 + size + (size % 2)
	end
	return SOUNDS .. name
end

local audio = nil
local function build_audio()
	if audio then pcall(audio.close); audio = nil end
	local ok, built = pcall(function()
		if not luanet then return nil end
		luanet.load_assembly('System')
		local SoundPlayer = luanet.import_type('System.Media.SoundPlayer')
		local function load(name, vol)
			if vol <= 0 then return nil end
			local p = SoundPlayer(scaled_copy(name, vol))
			p:Load()
			return p
		end
		local t = {enemy = {}, civilian = {}}
		for cell = 0, 8 do
			t.enemy[cell] = load('enemy' .. cell .. '.wav', A.vol.enemy)
			t.civilian[cell] = load('civilian' .. cell .. '.wav', A.vol.civilian)
		end
		t.hit = load('hit.wav', A.vol.effects)
		local okKill, kill = pcall(load, 'kill.wav', A.vol.effects)
		if okKill then t.kill = kill end
		local function each(fn)
			for _, kind in ipairs({'enemy', 'civilian'}) do for c = 0, 8 do if t[kind][c] then fn(t[kind][c]) end end end
			if t.hit then fn(t.hit) end
			if t.kill then fn(t.kill) end
		end
		return {
			play = function(kind, cell) local p = t[kind] and t[kind][cell]; if p then p:Play() end end,
			hit = function() if t.hit then t.hit:Play() end end,
			kill = function() if t.kill then t.kill:Play() end end,
			close = function() each(function(p) pcall(function() p:Dispose() end) end) end,
		}
	end)
	if ok and built then audio = built
	else note('Target sounds unavailable: ' .. tostring(built)) end
end
build_audio()

-- Text ---------------------------------------------------------------------------------
local BANK = 0x1E000
local BTN = {[0xEC] = {'A', 'A', 'B', 'C', 'C', 'B'},   -- draw blaster
             [0xEE] = {'B', 'C', 'A', 'A', 'B', 'C'},   -- cancel
             [0xF0] = {'C', 'B', 'C', 'B', 'A', 'A'}}   -- select / shoot
local NAMES = {'Metal Gear', 'Gillian', 'Mika', 'Togo', 'Driver', 'Chief', 'Harry', 'Napoleon', 'Jamie',
	'Employee', 'Man', 'Stella', 'Christy', 'Woman', 'Fukui the second', 'Miss Hayasaka', 'Mr. Togo',
	'Mr. Nakamura', 'Nakamura', 'Mr. Sasaki', 'Jeremy', 'Chie', 'Kiwi', 'Mr. Kushibuchi', 'Mr. Inamura',
	'Jordan', 'Konami', 'Vangie', 'Katrina', 'Passerby', 'P.A.', 'Doorman', 'Manager', 'Isabella',
	'Sparkster', 'Goemon', 'Mr. Ueda', 'Contra', 'Castlevania pair', 'Customer', 'Dracula',
	'Simon Belmont', 'Freeman', 'Ivan', 'Lisa', 'Parrot', 'Random'}

local function tidy(s)
	return (s:gsub('%s+', ' '):gsub('^%s+', ''):gsub('%s+$', ''))
end

-- Reads a message from the text bank. Returns plain text.
-- Reads text from the text bank. With toPageEnd it stops at a page break (F6), so a message
-- spread over several pages can be read one page at a time.
local function text_at(off, maxlen, toPageEnd)
	local a = BANK + off
	if a < BANK or a >= 0x7FFF0 then return '' end
	local n = math.min(maxlen or 1200, 0x80000 - a)
	local bytes = memory.read_bytes_as_array(a, n, D)
	local cfg = u8(0x78BA)
	local out = {}
	for i = 1, #bytes do
		local b = bytes[i]
		if b == 0xFF then break
		elseif b == 0xF6 and toPageEnd then break
		elseif b == 0xF2 or b == 0xF6 then out[#out + 1] = ' '
		elseif BTN[b] then out[#out + 1] = (BTN[b][cfg + 1] or '?')
		elseif b >= 0x20 and b < 0x7F then out[#out + 1] = string.char(b) end
	end
	return tidy(table.concat(out))
end

-- The pages of the message starting at off: a list of the offsets where each page begins.
-- A page break (F6) always starts a page. On Jordan's monitor (0x9745 is 6) the game also
-- shows 7 lines (the text has its own line breaks, F2, and a line holds up to 26 letters)
-- and then waits for a button, so the lines are counted here to know where each page starts.
local function message_pages(off)
	local a = BANK + off
	if a < BANK or a >= 0x7FFF0 then return {off} end
	local bytes = memory.read_bytes_as_array(a, math.min(1200, 0x80000 - a), D)
	local pages = {off}
	local jordan = u8(0x9745) == 6 or A.jordanScreen
	local wrap = true
	-- On Jordan's screen lines hold at least 28 characters (Mika's ID file has "criminals, but
	-- psychological" on one line), 7 to a page. The usual text box under the picture never
	-- wraps by itself: every line of the game's script ends in a line break (F2), and lines run
	-- up to about 38 letters in the proportional font, so only the breaks are counted there,
	-- 6 lines to a page. If a page turns out longer, the rest is read when it finishes
	-- printing; if shorter, the next page skips what was already read.
	local W, L = 28, 7
	if not jordan then W, L = 1000, 6 end
	local col, lines = 0, 1
	local i, n = 1, #bytes
	while i <= n do
		local b = bytes[i]
		if b == 0xFF then break end
		if b == 0xF6 then
			pages[#pages + 1] = off + i; col, lines = 0, 1; i = i + 1
		elseif b == 0xF2 then
			i = i + 1
			if wrap then
				col, lines = 0, lines + 1
				if lines > L then pages[#pages + 1] = off + i - 1; lines = 1 end
			end
		elseif b == 0x20 or not wrap then
			i = i + 1
		else
			-- One word: count its letters, then see whether it fits on the line.
			local j, len = i, 0
			while j <= n and bytes[j] ~= 0x20 and bytes[j] ~= 0xF2 and bytes[j] ~= 0xF6 and bytes[j] ~= 0xFF do
				if bytes[j] >= 0x20 and bytes[j] < 0x7F then len = len + 1 end
				j = j + 1
			end
			local need = col == 0 and len or col + 1 + len
			if need > W and col > 0 then
				lines = lines + 1
				if lines > L then pages[#pages + 1] = off + i - 1; lines = 1 end
				col = len
			else
				col = need
			end
			i = j
		end
	end
	return pages
end

local function speaker()
	local i = u8(0x9744)
	return NAMES[i] or ''
end

-- Menu items are stored in capitals; title case reads better with every speech synthesiser.
local function title_case(s)
	s = s:lower():gsub("(%a)([%w']*)", function(f, r) return f:upper() .. r end)
	s = s:gsub("I%.d%.", "I.D."):gsub(" Of ", " of "):gsub(" The ", " the "):gsub(" To ", " to ")
	s = s:gsub("'S ", "'s "):gsub("'S$", "'s")
	for _, ac in ipairs({'HQ', 'TV', 'CD', 'DNA', 'OK'}) do
		local low = ac:sub(1, 1) .. ac:sub(2):lower()
		s = s:gsub('%f[%a]' .. low .. '%f[%A]', ac)
	end
	return s
end

-- The menu is checked every frame. Its text is only read again when the item list changes
-- or the menu opens, because every text read makes BizHawk build a table, and thousands of
-- those a minute make .NET pause to clean up, which stutters the game's sound.
local menuCache, menuCacheKey = nil, nil
local function menu_items(fresh)
	local count = u8(0x9853)
	if count == 0 or count > 31 then return nil end
	local offs = {}
	for i = 0, count - 1 do offs[#offs + 1] = u16(0x9854 + i * 2) end
	local key = table.concat(offs, ',')
	if not fresh and key == menuCacheKey and menuCache then return menuCache end
	local items = {}
	for i = 1, count do
		local t = text_at(offs[i], 60)
		if t == '' then return nil end
		items[#items + 1] = title_case(t)
	end
	menuCache, menuCacheKey = items, key
	return items
end

-- State --------------------------------------------------------------------------------
local prev = {}
local msgFrame = -1000
local menuKey = nil

local function read_message()
	local t = text_at(u16(0x97D0))
	local who = speaker()
	if who ~= '' then t = who .. ': ' .. t end
	return t
end

-- One page of the current message, with "Page 2 of 3" when it has more than one page.
-- Returns nil if pos is not at the start of a page, unless containing is set, which reads the page pos is on.
local function read_page(start, pos, containing)
	local pages = message_pages(start)
	local lp = A.lastPage
	local n, from, stop, total
	if containing then
		-- Read again: the page holding the printer position, from the prediction.
		for i, at in ipairs(pages) do if pos >= at then n = i end end
		if not n then return nil end
		if lp and lp.msg == start and lp.from and lp.from <= pos then
			n, from, stop, total = lp.n, lp.from, lp.stop, lp.total
		else
			from, stop, total = pages[n], pages[n + 1], #pages
		end
	else
		if pos < start then return nil end
		if pos <= start + 1 then n = 1
		elseif lp and lp.msg == start and lp.from and pos > lp.from then n = lp.n + 1
		else
			n = 1
			for i, at in ipairs(pages) do if at <= pos + 1 then n = i end end
		end
		-- The rest of the message is laid out from where the game really started this page,
		-- skipping the page or line break the printer may still be sitting on.
		if pos > start + 1 then
			while pos < start + 1200 do
				local b = memory.read_u8(BANK + pos, D)
				if b ~= 0xF6 and b ~= 0xF2 and b ~= 0x20 then break end
				pos = pos + 1
			end
		end
		local rest = (pos <= start + 1) and pages or message_pages(pos)
		from, stop, total = (pos <= start + 1) and start or pos, rest[2], n - 1 + #rest
		-- Text the last page already read (it was guessed to fit there) is not read again.
		if n > 1 and lp and lp.msg == start and lp.stop and from < lp.stop and (not stop or lp.stop < stop) then
			local skip = lp.stop
			while skip < start + 1200 do
				local b = memory.read_u8(BANK + skip, D)
				if b ~= 0xF6 and b ~= 0xF2 and b ~= 0x20 then break end
				skip = skip + 1
			end
			from = skip
		end
	end
	local t = text_at(from, stop and (stop - from) or 1200, true)
	A.lastPage = {msg = start, from = from, stop = stop, n = n, total = total, extraDone = false}
	if n == 1 then
		local who = speaker()
		if who ~= '' then t = who .. ': ' .. t end
	end
	if total > 1 then
		t = t .. ' Page ' .. n .. ' of ' .. total .. '.'
		if n < total then t = t .. ' Press ' .. (BTN[0xF0][u8(0x78BA) + 1] or 'C') .. ' for the next page.' end
	end
	return t
end

-- Things the game only shows as pictures, added after the message that goes with them.
-- True when the current scene's text bank holds this text (lines can break anywhere, so
-- keep it short enough to sit on one line).
local function bank_has(text)
	local bytes = memory.read_bytes_as_array(BANK, 0x2000, D)
	local parts = {}
	for i = 1, #bytes, 2048 do parts[#parts + 1] = string.char(table.unpack(bytes, i, math.min(i + 2047, #bytes))) end
	return table.concat(parts):find(text, 1, true) ~= nil
end
local HOSTAGE_MARK = "I'll get the bastard for"   -- Junker HQ at the end of Act 2
local PICTURE_NOTES = {
	-- Alton Plaza: the big advertising screen. Plato's Cavern's number is needed to find the
	-- mask shop, and is only ever shown here.
	{'There are advertisements on all the buildings', 'The big screen cycles through adverts. Two show videophone numbers: Plato\'s Cavern, 69-1170, and Konami, 34-5678.'},
}
local function with_notes(t)
	-- Sounds are written <<sniff, sniff>>; the brackets would be read out as symbols.
	t = t:gsub('<<%s*', ''):gsub('%s*>>', '')
	-- "ACT 2 END" is only drawn, just before this question.
	if t:find('Would you like to save what has happened up to this point', 1, true) then
		return (bank_has(HOSTAGE_MARK) and 'Act 2 end. ' or 'End of the act. ') .. t
	end
	for _, n in ipairs(PICTURE_NOTES) do
		if t:find(n[1], 1, true) then return t .. ' ' .. n[2] end
	end
	return t
end

local function dialogue()
	local st = u8(0x9740)
	local start = u16(0x97D0)
	-- A new box (0x9740 becomes 2) is a new message or the next page of one. Some messages, like
	-- Jordan's instruction screens, follow on in the same box with only the message start
	-- changing. The page is read two frames after printing begins (0x9740 leaves 2), because
	-- the game sets up Jordan's screen as the first letters print; the printer position from
	-- while the box was opening says which page it is.
	-- 0x9745 is 6 while Jordan's screen prints, and goes back to 1 when a page ends, so it is
	-- remembered until the text box closes.
	if u8(0x9745) == 6 then A.jordanScreen = true elseif st == 0 then A.jordanScreen = false end
	if st == 2 then
		if prev.st ~= 2 then prev.waiting = true end
		prev.boxPos = u16(0x9746)
	end
	if prev.start and start ~= prev.start then
		prev.waiting = true
		prev.boxPos = start
	end
	if prev.waiting and st ~= 2 and st ~= 0 and not prev.readAt then
		prev.readAt = A.frame + 2   -- Jordan's screen is set up as the first letters print
	end
	if prev.waiting and prev.readAt and A.frame >= prev.readAt and st ~= 2 and st ~= 0 then
		prev.waiting, prev.readAt = false, nil
		local t = read_page(start, prev.boxPos or start)
		if t and t ~= '' then
			t = with_notes(t)
			last_message = t
			say(t)
			msgFrame = A.frame
		end
		-- If Jordan's screen only shows up a little later, the page is read again with its
		-- page breaks, so a long entry is never read as one block.
		prev.recheck = (not A.jordanScreen) and { until_ = A.frame + 20, start = start, pos = prev.boxPos or start } or nil
	elseif prev.recheck and A.jordanScreen then
		local r = prev.recheck
		prev.recheck = nil
		if start == r.start and A.frame <= r.until_ then
			local t = read_page(r.start, r.pos)
			if t and t ~= '' and t ~= last_message then last_message = t; say(t); msgFrame = A.frame end
		end
	elseif st == 0 or st == 2 then
		if st == 0 then prev.waiting = false end
		prev.readAt = nil
	end
	-- If a page turns out to hold more than was read (the game fitted in another word or two),
	-- the rest is read once the page has finished printing.
	local lp = A.lastPage
	if (st == 4 or st == 5) and prev.st ~= st and lp and lp.msg == start and lp.stop and not lp.extraDone then
		lp.extraDone = true
		local p = u16(0x9746)
		if p > lp.stop + 1 then
			local extra = text_at(lp.stop, p - lp.stop, true)
			if extra and extra:find('%w') then say(extra, false) end
		end
	end
	prev.st = st
	prev.start = start
end

-- Long menus (like Jordan's fact file) scroll in pages, and 0x9710 is the cursor's row on the
-- current page, with the page number at 0x9715. The game copies the highlighted item's text to
-- 0x96E9, so for a paged menu the item is found by that text.
local function letters(t) return (t or ''):upper():gsub('[^%w]', '') end
local pagedKey, pagedIndex = nil, nil
local function menu_index(items)
	local cur, page = u8(0x9710), u8(0x9715)
	if page == 0 and cur < #items then return cur end
	-- The whole highlighted text is part of the key, because the game updates that text a moment
	-- after the cursor, and many items start the same way ("Concerning Junker", "Concerning
	-- Snatchers"). BizHawk hashes it without making a table.
	local textKey
	if memory.hash_region then
		local ok, h = pcall(memory.hash_region, 0x96E9, 40, D)
		if ok then textKey = h end
	end
	if not textKey then
		local parts = {}
		for o = 0, 36, 4 do parts[#parts + 1] = memory.read_u32_be(0x96E9 + o, D) end
		textKey = table.concat(parts, '.')
	end
	local key = cur .. ':' .. page .. ':' .. textKey .. ':' .. table.concat(items, '|')
	if key == pagedKey then return pagedIndex end
	local raw = memory.read_bytes_as_array(0x96E9, 48, D)
	local chars = {}
	for i = 1, #raw do
		local b = raw[i]
		if b == 0xFF or b == 0 then break end
		if b >= 0x20 and b < 0x7F then chars[#chars + 1] = string.char(b) end
	end
	local sel = letters(table.concat(chars))
	local found = nil
	if sel ~= '' then
		for i, it in ipairs(items) do
			if letters(it) == sel then found = i - 1; break end
		end
	end
	if not found then
		local guess = cur + (math.max(page, 1) - 1) * 4
		if guess < #items then found = guess end
	end
	pagedKey, pagedIndex = key, found
	return found
end

-- Jordan's montage: each part is only a picture, so each choice is described.
local MONTAGE = {
	['Shape 1'] = 'smooth oval face with soft, rounded cheeks',
	['Shape 2'] = 'long face narrowing to a small chin, with deep lines down the cheeks',
	['Shape 3'] = 'oval face with sharp cheekbones and hollow, sunken cheeks',
	['Shape 4'] = 'broad face with heavy jowls and a wide chin',
	['Shape 5'] = 'wide cheekbones tapering to a narrow, pointed chin',
	['Shape 6'] = 'big square face with a broad, flat jaw',
	['Eyes 1'] = 'heavy-lidded, sleepy eyes under arched brows',
	['Eyes 2'] = 'a thin, straight visor over the eyes',
	['Eyes 3'] = 'sharply slanted brows angled down in an angry look',
	['Eyes 4'] = 'small, mild eyes with thin brows',
	['Eyes 5'] = 'big round glasses',
	['Eyes 6'] = 'thick, low brows over narrow, glaring eyes',
	['Nose 1'] = 'small, sharply pointed nose',
	['Nose 2'] = 'wide, flat nose with visible nostrils',
	['Nose 3'] = 'round, bulbous nose',
	['Nose 4'] = 'broad nose with flared nostrils',
	['Nose 5'] = 'large nose with big nostrils showing',
	['Nose 6'] = 'short, stubby nose',
	['Mouth 1'] = 'small, round mouth',
	['Mouth 2'] = 'thin, smiling curve',
	['Mouth 3'] = 'thin, tight lips',
	['Mouth 4'] = 'full, thick lips',
	['Mouth 5'] = 'open mouth showing teeth',
	['Mouth 6'] = 'wide mouth with clenched teeth',
	['Hair Style 1'] = 'thin, receding hair with a high bald forehead',
	['Hair Style 2'] = 'swept back to the collar, with a deep V-shaped widow\'s peak',
	['Hair Style 3'] = 'big, bouffant quiff',
	['Hair Style 4'] = 'short and neat, with a slight peak',
	['Hair Style 5'] = 'slicked straight back in combed lines',
	['Hair Style 6'] = 'flat, helmet-like cut',
}

local function menus()
	local active = u8(0x788D) == 1 and not A.keyboardActive
	if not active then
		if prev.menuActive then menuKey = nil end
		prev.menuActive = false
		return
	end
	local items = menu_items(not prev.menuActive)
	if not items then prev.menuActive = true; return end
	-- Jordan's name keyboard leaves an index of name groups (Abcde, Fghi...) flagged as a menu.
	if items[1] == 'Abcde' then prev.menuActive = true; A.kbIndexAt = A.frame; return end
	local key = table.concat(items, '|')
	local cur = menu_index(items)
	if not cur then prev.menuActive = true; return end
	-- The Metal Gear menu has Mod settings added after its last item.
	local total = #items
	for _, it in ipairs(items) do if it == 'Videophone' then total = total + 1 end end
	local label = items[cur + 1]
	if MONTAGE[label] then label = label .. ', ' .. MONTAGE[label] end
	local line = label .. ', ' .. (cur + 1) .. ' of ' .. total
	if A.modMenuOpen then prev.menuActive = true; return end
	-- When a paged menu turns the page, the cursor, page number and highlighted text change on
	-- different frames, so a paged menu's choice is only read once it has held for a few frames.
	if u8(0x9715) >= 1 then
		if line ~= prev.menuPending then prev.menuPending, prev.menuPendingAt = line, A.frame end
		if A.frame - prev.menuPendingAt < 6 then prev.menuActive = true; return end
	end
	if key ~= menuKey or not prev.menuActive then
		-- A menu that opens right after a line of dialogue waits for that line.
		if prev.dialWatch then
			if items[1] == 'Call' then line = 'Not in service. ' .. line end
			prev.dialWatch = false
		end
		say(line, (A.frame - msgFrame) > 150)
		menuKey = key
	elseif cur ~= prev.cursor then
		say(line)
	end
	prev.cursor = cur
	prev.menuActive = true
	A.menu = items
end

-- System screens (backup RAM choice, title, options) ----------------------------------
local FP = {0x0A, 0x39, 0x00, 0x01, 0x00, 0x00, 0xCD, 0xAC}
-- Checked every frame, so it reads two plain numbers rather than making a table.
local function boot_module()
	return memory.read_u32_be(0x28826, D) == 0x0A390001 and memory.read_u32_be(0x2882A, D) == 0x0000CDAC
end
local CONTROLS = {
	[0] = 'A draw blaster, B cancel, C select and shoot', 'A draw blaster, B select and shoot, C cancel',
	'A cancel, B draw blaster, C select and shoot', 'A select and shoot, B draw blaster, C cancel',
	'A select and shoot, B cancel, C draw blaster', 'A cancel, B select and shoot, C draw blaster'}
local function option_line(c)
	if c == 0 then return 'Device, ' .. (u8(0x78B9) == 1 and 'joypad and gun' or 'joypad only') .. ', 1 of 5'
	elseif c == 1 then return 'Controls, ' .. (CONTROLS[u8(0x78BB)] or 'unknown') .. ', 2 of 5'
	elseif c == 2 then return 'Sound mode, ' .. (u8(0x78A3) == 1 and 'mono' or 'stereo') .. ', 3 of 5'
	elseif c == 3 then return 'Gun adjust, 4 of 5'
	elseif c == 4 then return 'Quit, 5 of 5. Press C to leave options and start.' end
	return nil
end

local function bcd(b) return math.floor(b / 16) * 10 + b % 16 end
local function file_line(slot)
	local a = 0x28644 + slot * 8
	local saves = u8(a)
	local label = 'File ' .. (slot + 1) .. ', '
	if saves == 0xFF then return label .. 'no data' end
	local h, m = bcd(u8(a + 2)), bcd(u8(a + 3))
	local t = (h > 0) and (h .. (h == 1 and ' hour ' or ' hours ') .. m .. ' minutes') or (m .. (m == 1 and ' minute' or ' minutes'))
	return label .. 'played ' .. t .. ', saved ' .. saves .. (saves == 1 and ' time' or ' times')
end

local function system_screens()
	local s7, s9 = u8(0x7897), u8(0x7899)
	local screen = nil
	if boot_module() then
		if s7 == 0 and s9 == 2 then screen = 'bram'
		elseif s7 == 9 then screen = 'title'
		elseif s7 == 0x0A then screen = 'files'
		elseif s7 == 0x0B then screen = 'options' end
	end
	if screen ~= prev.screen then
		prev.screenValue = nil
		if screen == 'title' then say('Snatcher title screen.')
		elseif screen == 'bram' then say('Which backup memory will you use?')
		elseif screen == 'files' then say('Investigation files. Choose a file with up and down, then press Start.')
		elseif screen == 'options' then say('Options.') end
	end
	prev.screen = screen
	local value = nil
	if screen == 'bram' then
		-- Only the lowest bit is the cursor; the game can keep other flags in the rest of the byte.
		value = (u8(0xCDAC) % 2 == 1) and 'CD backup RAM cart, 2 of 2' or 'Internal backup RAM, 1 of 2'
	elseif screen == 'title' then
		-- Mod settings is added after the last choice.
		local c = u8(0x7F79)
		if c == 1 then value = 'Continue, 2 of 3. Press Start.'
		elseif c == 3 then value = 'New game, 1 of 3. Press Start.'
		else value = 'New game, 1 of 2. Press Start.' end
	elseif screen == 'files' then
		local c = u8(0x78B7)
		if c <= 3 then value = file_line(c) end
	elseif screen == 'options' then
		value = option_line(u8(0x28AD9))
	end
	if A.modMenuOpen then return end
	if value and value ~= prev.screenValue then
		say(value, prev.screenValue ~= nil)
	end
	prev.screenValue = value
	A.screenValue = value
end

-- Videophone keypad ---------------------------------------------------------------------
-- 0x9719 is 10 and 0x97F1 is 6 while the number pad is up. 0x97F0 is the key cursor (7 + row*12 + col*2),
-- 0x97F2 the number of digits typed, and the digits are at 0x9759.
local KEYS = {{'1', '2', '3'}, {'4', '5', '6'}, {'7', '8', '9'}, {'star', '0', 'hash'}}
local function digit_name(b)
	if b == 0x2A then return 'star' elseif b == 0x23 then return 'hash' end
	if b >= 0x30 and b <= 0x39 then return string.char(b) end
	return nil
end
local function typed()
	local n = u8(0x97F2)
	if n == 0 or n > 10 then return '', n end
	local t = {}
	local b = memory.read_bytes_as_array(0x9759, n, D)
	for i = 1, n do
		local d = digit_name(b[i])
		if not d then return nil, n end   -- the game has not written this digit yet
		t[#t + 1] = d
	end
	return table.concat(t, ' '), n
end
local function phone()
	-- 0x97F1 becomes 6 once the pad has finished drawing its empty digit boxes. 0x9719 is 10
	-- for the videophone and 13 for a number to answer (Katrina asking her father's age); both
	-- use the same keypad.
	local mode = u8(0x9719)
	local on = (mode == 10 or mode == 13) and u8(0x97F1) == 6 and u8(0x97F0) >= 7
	local key = nil
	if on then
		local v = u8(0x97F0) - 7
		local row, col = math.floor(v / 12), math.floor((v % 12) / 2)
		key = KEYS[row + 1] and KEYS[row + 1][col + 1]
	end
	local digits, n = typed()
	if on and digits == nil then return end   -- try again next frame
	local sel = BTN[0xF0][u8(0x78BA) + 1] or 'C'
	local del = BTN[0xEE][u8(0x78BA) + 1] or 'B'
	-- The pad is announced a few frames after it appears: the game puts the cursor back on 0
	-- just after the pad shows, so the key from the last call would be read first.
	if on and not prev.phone then prev.phoneIntroAt = A.frame + 20 end
	if on and prev.phoneIntroAt then
		if A.frame < prev.phoneIntroAt then
			prev.phone, prev.phoneKey, prev.phoneCount, prev.phoneDigits, prev.phoneMode = on, key, n, digits, mode
			return
		end
		prev.phoneIntroAt = nil
		if mode == 13 then
			say('Number pad. Arrows choose a key, ' .. sel .. ' types it, ' .. del .. ' deletes, and Start enters the answer. Key ' .. (key or '?') .. '.', false)
		else
			say('Dial a number. Arrows choose a key, ' .. sel .. ' types it, ' .. del .. ' deletes. A listed number dials as soon as its 6th digit is typed. The pad cannot be closed without dialling: to give up, type 10 keys. Key ' .. (key or '?') .. '.', false)
		end
	elseif on then
		-- A number the game knows dials as soon as its 6th digit is typed. Any other number
		-- stays on the pad until all 10 keys are typed, which would otherwise look like nothing
		-- happening.
		if mode == 10 and n == 6 and (prev.phoneCount or 0) ~= 6 and prev.phoneSixAt == nil then prev.phoneSixAt = A.frame end
		if mode == 10 and n == 6 and prev.phoneSixAt and A.frame - prev.phoneSixAt >= 45 then
			prev.phoneSixAt = false
			say('That number is not listed, so it has not dialled. ' .. del .. ' deletes digits; 4 more keys dial it anyway, which is also the only way to close the pad.', false)
		end
		if n ~= 6 then prev.phoneSixAt = nil end
		if n > (prev.phoneCount or 0) then say('Number: ' .. digits)
		elseif n < (prev.phoneCount or 0) then say(n == 0 and 'Deleted. No digits.' or ('Deleted. ' .. digits))
		elseif key ~= prev.phoneKey then say(key or '?') end
	elseif prev.phone and (prev.phoneCount or 0) > 0 then
		-- The videophone dials on the key that completes 6 or 10 digits, before that key can be
		-- read from the number, so it is added from the key the cursor was on.
		local digits = prev.phoneDigits
		if prev.phoneMode == 10 and (prev.phoneCount == 5 or prev.phoneCount == 9) and prev.phoneKey then
			digits = digits .. ' ' .. prev.phoneKey
		end
		say((prev.phoneMode == 13 and 'Entered ' or 'Dialling ') .. digits .. '.')
		-- A number not in service only shows a picture and goes back to the Call menu. Any call
		-- that connects or rings out shows text first.
		if prev.phoneMode == 10 then prev.dialWatch = true end
	end
	if prev.dialWatch and u8(0x9740) ~= 0 then prev.dialWatch = false end
	prev.phone, prev.phoneKey, prev.phoneCount, prev.phoneDigits = on, key, n, digits
	if on then prev.phoneMode = mode end
	if on then A.screenValue = (digits ~= '' and ('Number so far: ' .. digits .. '. ') or 'No digits yet. ') .. 'Key ' .. (key or '?') .. '.' end
end

-- Captions -------------------------------------------------------------------------------
-- Words drawn as pictures (opening titles, credits, place names). Each is recognised by a
-- fingerprint of the tiles on screen; only exact matches are spoken.
local CAPTIONS = {
	-- Shown when the chosen backup memory is not set up (formatted), so the game cannot save.
	[3446929719] = 'Return to control screen, initialize at option screen. Press Start button. The backup memory is not set up, so the game cannot save. See the Read Me to fix it.',
	[278137101] = 'This story is dedicated to all those cyberpunks who fight against injustice and corruption every day of their lives.',
	[4160089066] = 'Moscow, June 6, 1996.',
	[2820040163] = '50 years later.',
	[1236396727] = 'Japan.',
	[3934140968] = 'Cast.',
	[1592088032] = 'Gillian Seed: Jeff Lupetin.',
	[1613554130] = 'Metal Gear: Lucy Childs.',
	[3294450833] = 'Random Hajile: Jim Parks.',
	[1441457580] = 'Benson Cunningham: Ray Van Steen.',
	[3352181745] = 'Jamie Seed: Susan Mele.',
	[3195745618] = 'Mika Slayton: Kimberley Harne.',
	[3145688937] = 'Katrina Gibson: Lynn Foosaner.',
	[582603916] = 'Staff.',
	[4267799833] = 'Producer: Tomikazu Kirita.',
	[3012167848] = 'Creator: Hideo Kojima.',
	[2782902699] = 'Character design: Tomiharu Kinoshita.',
	[3798256822] = 'Director: Yoshinori Sasaki.',
	[925461108] = 'Assistant director: Mitsuhiro Togo.',
	[3068850013] = 'Supervisor: Jeremy Blaustein.',
	[149693222] = 'Main programmer: Masahiko Saito.',
	[191975847] = 'Sub programmer: Hidenari Inamura.',
	[2506473868] = 'Scenario compiler: Toshiya Adachi.',
	[1773824719] = 'Graphic designers: Satoshi Kushibuchi and Keita Nose.',
	[1317854262] = 'Music and sound: Konami Kukeiha Club.',
	[3154428970] = 'Translator: Scott T. Hards.',
	[621180609] = 'Special thanks: Michael Blaustein.',
	[12793204] = 'Produced by Konami Co., Ltd.',
	[2137390751] = 'Konami Omni Building, Junker Headquarters.',
	-- Gibson's floppy disk, read on his computer. The text scrolls up by itself.
	[1377537673] = "Gibson's disk. Snatcher Investigation File. "
		.. 'Why do snatchers appear in the winter? Why are snatchers nocturnal? I believe I have found the answer to these questions. '
		.. "Snatchers' vampire-like behavior is due to their desire to avoid exposure to sunlight. The reason they dislike sunlight is because of their defective artificial skin. "
		.. 'Long-term exposure to ultraviolet rays causes overproduction of melanocytes in the epidermis of their artificial skin, leading to a form of skin cancer with the characteristics of melanoma. '
		.. 'In other words, what we call simple sunburn is fatal to them. '
		.. 'This relationship between ultraviolet rays and their artificial skin should give us a way to track them down. It should take at least six more months before they can develop a form of skin which overcomes this defect. '
		.. 'These conclusions suggest several useful methods for locating and identifying snatchers. '
		.. 'One: investigate skin condition. Check for any evidence of melanoma. '
		.. 'Two: check for odor. Cancer cells secrete a unique, foul odor. '
		.. 'Three: the presence of pollen. Snatchers are believed to hide in areas plentiful in SNOW-9, a snow-like, bio-engineered pollen crystal. As such, SNOW-9 can always be detected in places they appear. SNOW-9 is an allergen, causing throat pain and sneezing. '
		.. 'Four: possession of sunscreen. In order to protect their skin from ultraviolet rays, snatchers use sunscreen even in the dead of winter. This is due to sunscreen\'s ability to block the ultraviolet rays. '
		.. 'Of these techniques, one and four should prove particularly useful. In addition, besides working to prevent this skin cancer, snatchers maintain facilities for treating artificial skin which has actually become cancerous. I have succeeded in identifying the hospital where this is performed. '
		.. 'P.S. Watch out for a bounty hunter named Random Hajile.',
}
local function caption_fingerprint()
	local h, n = 0, 0
	for r = 0, 27 do
		local row = memory.read_bytes_as_array(0xE000 + r * 128, 80, 'VRAM')
		for c = 0, 39 do
			local e = row[c * 2 + 1] * 256 + row[c * 2 + 2]
			if e % 2048 ~= 0 then
				n = n + 1
				h = (h * 31 + (r * 64 + c) * 7 + e) & 0xFFFFFFFF
				if n <= 24 then
					local t = (e % 2048) * 32
					h = (h * 31 + memory.read_u8(t + 8, 'VRAM') * 256 + memory.read_u8(t + 20, 'VRAM')) & 0xFFFFFFFF
				end
			end
		end
	end
	return h
end
local vramOK = pcall(memory.read_u8, 0, 'VRAM')
-- BizHawk can hash the tile map itself without making a table, so the full fingerprint is
-- only worked out when the screen has actually changed.
-- The hash covers the tile graphics and the tile map. Captions never share the screen with
-- a command menu, so nothing is checked while a menu is up.
local HASH_LEN = 0xE000 + 28 * 128
local hashOK = memory.hash_region and pcall(memory.hash_region, 0, HASH_LEN, 'VRAM')
local lastMapHash = nil
note('Screen change check: ' .. (hashOK and 'on' or 'unavailable, using the slower check'))
-- The morgue reconstruction (Act 2) has no text: the faces are only drawn. The monitor
-- screen keeps one fingerprint while each face is rebuilt; when it is left, the face that
-- was shown is named. Faces always come in this order. It only starts straight after
-- Gillian asks for the reconstruction, so no other screen can set it off.
local RECON_FP = 2878674126
local RECON_FACES = {
	'Freddy Nielsen, the taxi driver',
	'Lisa Nielsen, his wife',
	'Chin Shu Oh, the director of Queens Hospital',
	'Benson Cunningham, the Junker chief',
}
local function reconstruction(fp)
	if fp == RECON_FP and not prev.reconN and last_message:find('reconstruction thing', 1, true) then
		prev.reconN = 0
		say('On the monitor, Metal Gear rebuilds the faces of the victims from their skulls, one at a time.', false)
	elseif prev.caption == RECON_FP and fp ~= RECON_FP and prev.reconN then
		prev.reconN = prev.reconN + 1
		local who = RECON_FACES[prev.reconN]
		if who then say('Face ' .. prev.reconN .. ' of ' .. #RECON_FACES .. ' is ' .. who .. '.', false) end
	end
end
local function captions()
	if not vramOK or A.frame % 8 ~= 0 then return end
	-- A command menu ends any reconstruction, so it can be watched again from the start.
	if u8(0x788D) == 1 then prev.reconN = nil end
	if u8(0x78E9) ~= 0 or u8(0x788D) == 1 then return end
	if hashOK then
		local h = memory.hash_region(0, HASH_LEN, 'VRAM')
		if h == lastMapHash then return end
		lastMapHash = h
	end
	local ok, fp = pcall(caption_fingerprint)
	if not ok then return end
	if fp ~= prev.caption then
		reconstruction(fp)
		prev.caption = fp
		local text = CAPTIONS[fp]
		if text and text ~= prev.captionText then
			say(text, false)
			prev.captionText = text
		elseif not text then
			prev.captionText = nil
		end
	end
end

-- Shooting -----------------------------------------------------------------------------
-- Each cell's target kind: 1 is an ordinary enemy, 2 a civilian. Bosses use other odd kinds
-- for their different attacks (Lisa's head attacks are 3 and 7, her body 5), and every one of
-- them hurts you if it is left, so all odd kinds count as enemies.
local function is_enemy(kind) return kind % 2 == 1 and kind < 16 end
local CELLS = {[0] = 'up left', 'up', 'up right', 'left', 'center', 'right', 'down left', 'down', 'down right'}
local shot = {active = false, cells = {}, born = {}, life = nil}
-- At the end of Act 2 the Chief hides behind Mika, who is chained in the middle. Whenever your
-- blaster is out and pointed anywhere in her column, he shoots you several times a second, so
-- the scene is recognised (by a line in its text bank) to warn you and to keep aim off her.
local function hostage_scene() return bank_has(HOSTAGE_MARK) end
-- In that scene the Chief also leans out from behind Mika's arms (kind 3, left or right):
-- a shot there hits her and costs you two lives, so it is not a target.
local function shielded(kind) return shot.hostage and kind == 3 end
local function foe(kind) return is_enemy(kind) and not shielded(kind) end
local dbg = nil

-- Directions that point the blaster at each grid cell (nothing held means the center).
local AIM = {[0] = {Up = true, Left = true}, {Up = true}, {Up = true, Right = true}, {Left = true}, {},
	{Right = true}, {Down = true, Left = true}, {Down = true}, {Down = true, Right = true}}
-- BizHawk reports the directions aim assist pressed on the last frame as if they were held,
-- so only a direction aim assist did not press counts as the player aiming.
local aimHeld = {}
local function player_aiming()
	local ok, pad = pcall(joypad.getimmediate)
	if not ok or type(pad) ~= 'table' then return false end
	for _, d in ipairs({'Up', 'Down', 'Left', 'Right'}) do
		if (pad['P1 ' .. d] or pad[d]) and not aimHeld[d] then return true end
	end
	return false
end
local function press(buttons)
	local t = {}
	for k, v in pairs(buttons) do t['P1 ' .. k] = v end
	pcall(joypad.set, t)
end

-- Where aim rests when there is nothing to shoot: the middle, unless a civilian is in the
-- middle column. Then it rests on the last enemy's spot, or on the left or right, so the
-- blaster never points at them. With Mika chained up at the end of Act 2 it rests in a corner.
local function rest_cell()
	local busy = {}
	for c = 0, 8 do
		local st = shot.cells[c] or 0
		if math.floor(st / 16) == 2 and st % 16 <= 4 then busy[c % 3] = true end
	end
	if shot.hostage then
		-- Mika fills the middle column and her arms reach the middle row: rest in a corner.
		local last = shot.lastAim
		if last == 0 or last == 2 or last == 6 or last == 8 then return last end
		return 6
	end
	if not busy[1] then return nil end
	local last = shot.lastAim
	if last and not busy[last % 3] then return last end
	if not busy[0] then return 3 end
	if not busy[2] then return 5 end
	return nil
end
local function aim_at(c, extra)
	local dir = c and AIM[c] or {}
	local t = {Up = dir.Up or false, Down = dir.Down or false, Left = dir.Left or false, Right = dir.Right or false}
	if extra then t[extra] = true end
	press(t)
	aimHeld = {Up = dir.Up, Down = dir.Down, Left = dir.Left, Right = dir.Right}
end
local function aim_assist(phase)
	if not A.aim or phase ~= 2 then aimHeld = {}; return end
	-- Draw the blaster once at the start of each scene (whichever button Options gives "draw").
	if u8(0x80E1) == 0 and (shot.drawTries or 0) < 3 and A.frame >= (shot.drawAt or 0) then
		local letter = BTN[0xEC][u8(0x78BA) + 1] or 'A'
		local rest = not player_aiming() and rest_cell()
		if rest then aim_at(rest, letter) else press({[letter] = true}) end
		shot.drawTries = (shot.drawTries or 0) + 1
		shot.drawAt = A.frame + 20
		return
	end
	if player_aiming() then aimHeld = {}; return end     -- your own D pad always wins
	local best, born = nil, nil
	for c = 0, 8 do
		local st = shot.cells[c] or 0
		local kind, ph = math.floor(st / 16), st % 16
		if foe(kind) and ph >= 1 and ph <= 4 and (not born or shot.born[c] < born) then best, born = c, shot.born[c] end
	end
	if best then
		shot.lastAim = best
		aim_at(best)
	else
		local rest = rest_cell()
		if rest then aim_at(rest) else aimHeld = {} end
	end
end

-- The enemy beacon: one enemy at a time (the one that has been there longest, which is also
-- where aim assist points) beeps from its position over and over. It starts slow and speeds
-- up the longer that enemy stays, because enemies attack if they are left too long.
local function beacon_interval(age)
	return math.max(7, math.floor(48 - age * 0.34))   -- frames: about 0.8 s down to about 0.12 s
end
local function oldest_enemy()
	local best, born = nil, nil
	for c = 0, 8 do
		local st = shot.cells[c] or 0
		local kind, ph = math.floor(st / 16), st % 16
		if foe(kind) and ph >= 1 and ph <= 4 and (not born or shot.born[c] < born) then best, born = c, shot.born[c] end
	end
	return best
end
local function beacon()
	local c = oldest_enemy()
	if c ~= shot.beaconCell then
		shot.beaconCell = c
		shot.beaconNext = A.frame          -- a new target beeps straight away
	end
	if not c or not A.beeps or not audio then return end
	if A.frame >= (shot.beaconNext or 0) and A.frame >= (shot.quietUntil or 0) then
		audio.play('enemy', c)
		shot.beaconNext = A.frame + beacon_interval(A.frame - (shot.born[c] or A.frame))
	end
end

local function check_life()
	local life = u8(0x892D)
	if shot.life and life < shot.life and life < 32 then
		if audio then audio.hit() end
		shot.quietUntil = A.frame + 15
		say(life == 0 and 'Hit! Life 0. You are down.' or ('Hit! Life ' .. life .. '.'), false)
	end
	shot.life = life
end

local function shooting()
	local phase = u8(0x78E9)
	local on = phase == 1 or phase == 2
	-- The shooting range flags a scene for a moment before it sets your life; wait for it.
	if on and not shot.active and u8(0x892D) == 0 then on = false end
	if on ~= shot.active then
		if not on and shot.active then check_life() end   -- the last hit can land as the scene ends
		shot.active = on
		shot.cells, shot.born, shot.lastAim = {}, {}, nil
		shot.drawTries, shot.drawAt, shot.drawn = nil, nil, nil
		shot.beaconCell, shot.beaconNext, shot.quietUntil = nil, nil, nil
		if on then
			shot.life = u8(0x892D)
			shot.hostage = hostage_scene()
			local hint = ''
			if not A.aim and u8(0x80E1) ~= 1 then
				-- Without aim assist nothing draws the blaster for you, so say which button does.
				local letter = BTN[0xEC][u8(0x78BA) + 1] or 'A'
				local where = A.genesis_where and A.genesis_where(letter)
				hint = ' Draw your blaster with ' .. (where or letter) .. '.'
			end
			if A.aim then
				local fire = BTN[0xF0][u8(0x78BA) + 1] or 'C'
				local where = A.genesis_where and A.genesis_where(fire)
				hint = ' Aim assist on. Fire with ' .. (where or fire) .. '.'
			end
			if shot.hostage then
				hint = hint .. (A.aim and ' Mika is chained in the middle. Shoot only where you hear Enemy: when the Chief leans out from behind her, a shot hits her and costs you two lives. Aim assist keeps your aim off her.'
					or ' Mika is chained in the middle with her arms out. Shoot only where you hear Enemy, and keep your aim in a corner otherwise: while you point at her the Chief shoots you, and a shot that hits her costs you two lives.')
			end
			say('Shooting! Life ' .. shot.life .. '.' .. hint, false)
			if not dbg then dbg = io.open(folder .. 'snatcher-shooting.log', 'a') end
			if dbg then dbg:write(os.date('%H:%M:%S'), ' shooting start\n') end
		else
			if dbg then dbg:write(os.date('%H:%M:%S'), ' shooting end\n'); dbg:flush() end
			-- Some scenes go straight on into speech with no text, so say that it is over.
			local life = shot.life or 0
			if life > 0 then say('Shooting over. Life ' .. life .. '.', false) end
		end
	end
	if not on then return end
	local drawn = u8(0x80E1) == 1
	if drawn then shot.drawTries = 99 end   -- drawn once: from now on holstering is your choice
	if shot.drawn ~= nil and drawn ~= shot.drawn and phase == 2 then
		say(drawn and 'Blaster ready.' or 'Blaster away.', false)
	end
	shot.drawn = drawn
	local spoken = 0
	for c = 0, 8 do
		local base = 0x8400 + c * 0x50
		local alive = u8(base + 1) == 1
		local st = alive and u8(base + 0x24) or 0
		local old = shot.cells[c] or 0
		if st ~= old then
			if dbg then dbg:write(string.format('%d cell %d %02X->%02X\n', A.frame, c, old, st)) end
			local kind = math.floor(st / 16)
			local ph = st % 16
			local oldkind = math.floor(old / 16)
			-- A new target: state goes from empty (or another target) to an appearing phase.
			if ph <= 2 and (old == 0 or oldkind ~= kind or (old % 16) >= 3) and (foe(kind) or kind == 2 or shielded(kind)) then
				shot.born[c] = A.frame
				local what = foe(kind) and ('Enemy ' .. CELLS[c])
					or shielded(kind) and ('Chief behind Mika, ' .. CELLS[c] .. ", don't shoot")
					or ('Civilian ' .. CELLS[c] .. ", don't shoot")
				if (kind == 2 or shielded(kind)) and A.beeps and audio then
					audio.play('civilian', c)
					shot.quietUntil = A.frame + 12
				elseif foe(kind) and A.beeps and audio and shot.beaconCell and shot.beaconCell ~= c then
					-- the beacon is busy with an older enemy: one beep so you still hear where this one is
					audio.play('enemy', c)
				end
				if A.voice then
					-- Enemies cut in at once; civilians wait their turn so they never cut off an enemy.
					say(what, foe(kind) and spoken == 0)
					spoken = spoken + 1
				end
			-- Shot: an enemy passes through 6 to 7, a civilian jumps straight to 7.
			elseif (ph == 7 and (old % 16) ~= 7 and (old % 16) ~= 6) or (ph == 6 and (foe(kind) or shielded(kind))) then
				if shielded(kind) then
					say('You hit Mika!')
				elseif foe(kind) then
					if A.beeps and audio then audio.kill(); shot.quietUntil = A.frame + 10 end
				elseif kind == 2 then
					say('You shot a civilian!')
				end
			end
			shot.cells[c] = st
		end
	end
	check_life()
	beacon()
	aim_assist(phase)
end

-- Dark rooms ---------------------------------------------------------------------------
-- In a dark room Metal Gear's light is moved by holding B with the direction pad, and Look and
-- Investigate act on whatever is in the middle of the beam, which is hard to aim blind. The
-- beam's place is at 0x96D0 (x) and 0x96D4 (y), signed 16.16, x -71 to 68 and y -39 to 36,
-- and 0x79FE is 1 while the light is on. The game turns the place into a cell of a 36 by 20
-- grid (code found by its first instructions, move.w $96D0,d0 / addi.w #$48,d0); a grid byte
-- of 0 is nothing, 8 the edge of something, 9 between two things, and any other a thing.
local LIGHT_SIG = {0x30, 0x39, 0x00, 0x00, 0x96, 0xD0, 0x06, 0x40, 0x00, 0x48}
-- Names of the things in rooms checked in play, by a hash of their grid.
local LIGHT_ROOMS = {
	[0xA675C10E] = {'the picture on the wall', 'the desk', 'the drawer', 'the vase', 'the rails on the floor', 'the monitor', 'the whiteboard'},
}
local light = {code = nil, scanned = false, active = false}
local function light_code()
	if light.code then
		local ok, b = pcall(memory.read_bytes_as_array, light.code, #LIGHT_SIG, D)
		if ok then
			local same = true
			for i = 1, #LIGHT_SIG do if b[i] ~= LIGHT_SIG[i] then same = false; break end end
			if same then return light.code end
		end
		light.code = nil
	end
	-- Searched once each time the light comes on, as the search takes a moment.
	if light.scanned then return nil end
	light.scanned = true
	local ok, mem = pcall(memory.read_bytes_as_array, 0x8000, 0x18000, D)
	if not ok then return nil end
	for i = 1, #mem - 40 do
		if mem[i] == 0x30 and mem[i + 4] == 0x96 and mem[i + 5] == 0xD0 then
			local same = true
			for j = 1, #LIGHT_SIG do if mem[i + j - 1] ~= LIGHT_SIG[j] then same = false; break end end
			if same then light.code = 0x8000 + i - 1; return light.code end
		end
	end
	return nil
end
local function light_grid(code)
	-- The grid lookup follows: mulu.w #width,d0 / lea grid,a0.
	local at = code + 0x38
	if u16(at) ~= 0xC0FC or u16(at + 4) ~= 0x41F9 then return nil end
	local width, addr = u16(at + 2), memory.read_u32_be(at + 6, D)
	if width ~= 36 or addr <= 0 or addr >= 0x80000 then return nil end
	local ok, g = pcall(memory.read_bytes_as_array, addr, width * 20, D)
	if not ok then return nil end
	local h = 0
	for i = 1, #g do h = (h * 31 + g[i]) & 0xFFFFFFFF end
	return g, h
end
local function light_name(id)
	if id == 0 then return 'nothing' end
	if id == 9 then return 'between two things' end
	local names = LIGHT_ROOMS[light.hash]
	return names and names[id] or ('thing ' .. id)
end
local function light_cell()
	local x = memory.read_s16_be(0x96D0, D)
	local y = memory.read_s16_be(0x96D4, D)
	local col = math.max(0, math.min(35, (x + 0x48) // 4))
	local row = math.max(0, math.min(19, (y + 0x28) // 4))
	return col, row, light.grid[row * 36 + col + 1] or 0
end
-- Where each thing is: the middle of its cells.
local function light_things()
	local sum = {}
	for i, id in ipairs(light.grid) do
		if id ~= 0 and id ~= 8 and id ~= 9 and id < 0x10 then
			local s = sum[id] or {n = 0, c = 0, r = 0}
			s.n, s.c, s.r = s.n + 1, s.c + (i - 1) % 36, s.r + (i - 1) // 36
			sum[id] = s
		end
	end
	local list = {}
	for id, s in pairs(sum) do
		if s.n >= 4 then list[#list + 1] = {id = id, c = s.c / s.n, r = s.r / s.n} end
	end
	return list
end
local function direction(dc, dr)
	local parts = {}
	local far = math.sqrt(dc * dc + dr * dr)
	if dr <= -1.5 then parts[#parts + 1] = 'up' elseif dr >= 1.5 then parts[#parts + 1] = 'down' end
	if dc <= -1.5 then parts[#parts + 1] = 'left' elseif dc >= 1.5 then parts[#parts + 1] = 'right' end
	if #parts == 0 then return 'here' end
	local s = table.concat(parts, ' and ')
	if far < 6 then s = 'a little ' .. s elseif far > 18 then s = 'far ' .. s end
	return s
end
local function nearest_thing(col, row)
	local best, bestD = nil, nil
	for _, t in ipairs(light_things()) do
		local d = (t.c - col) ^ 2 + (t.r - row) ^ 2
		if not bestD or d < bestD then best, bestD = t, d end
	end
	return best
end
local function light_here(col, row, id)
	if id == 8 then
		local t = nearest_thing(col, row)
		return 'Edge of ' .. (t and light_name(t.id) or 'something') .. ', not in the middle of the beam'
	end
	return id == 0 and 'Nothing' or (light_name(id):gsub('^%l', string.upper))
end
function A.light_hint()
	local col, row, id = light_cell()
	local list = light_things()
	for _, t in ipairs(list) do t.d = (t.c - col) ^ 2 + (t.r - row) ^ 2 end
	table.sort(list, function(a, b) return a.d < b.d end)
	local parts = {'Beam on ' .. light_here(col, row, id):gsub('^%u', string.lower) .. '.'}
	for _, t in ipairs(list) do
		if t.id ~= id then parts[#parts + 1] = light_name(t.id):gsub('^%l', string.upper) .. ': ' .. direction(t.c - col, t.r - row) .. '.' end
	end
	return table.concat(parts, ' ')
end
local function flashlight()
	if u16(0x79FE) ~= 1 then light.scanned = false end
	local on = u16(0x79FE) == 1 and light_code() ~= nil
	local grid, hash
	if on then grid, hash = light_grid(light.code) end
	if not grid then
		if light.active then light.active = false; light.cell = nil end
		return
	end
	light.grid, light.hash = grid, hash
	if not light.active then
		light.active = true
		light.cell, light.pending, light.told = nil, nil, false
	end
	-- Only while a command menu is up: that is when the beam can move.
	if u8(0x788D) ~= 1 or u8(0x9740) ~= 0 then return end
	if not light.told then
		light.told = true
		say(A.light_intro(), false)
	end
	local col, row, id = light_cell()
	local key = id == 8 and ('8:' .. (nearest_thing(col, row) or {id = 0}).id) or tostring(id)
	if key ~= light.cell then
		-- Wait until the beam has rested on the new spot for a few frames.
		if light.pending ~= key then light.pending, light.pendingAt = key, A.frame end
		if A.frame - light.pendingAt >= 4 then
			light.cell = key
			say(light_here(col, row, id) .. '.')
		end
	else
		light.pending = nil
	end
end

function A.targets()
	if light.active then return A.light_hint() end
	if not shot.active then return 'Not in a shooting scene.' end
	local list = {}
	for c = 0, 8 do
		local st = shot.cells[c] or 0
		local kind, phase = math.floor(st / 16), st % 16
		if (foe(kind) or kind == 2 or shielded(kind)) and phase <= 4 then
			list[#list + 1] = (foe(kind) and 'enemy ' or shielded(kind) and 'Chief behind Mika ' or 'civilian ') .. CELLS[c]
		end
	end
	local s = 'Life ' .. u8(0x892D) .. '. '
	if #list == 0 then return s .. 'No targets showing.' end
	return s .. table.concat(list, ', ') .. '.'
end

-- Controls ------------------------------------------------------------------------------
-- BizHawk's own button settings say which keyboard keys and controller buttons are the Genesis
-- pad. They are read from config.ini so the mod menu follows them; these are BizHawk's defaults.
local PAD = {
	Up = {'Up', 'X1 DpadUp', 'X1 LStickUp', 'J1 POV1U'}, Down = {'Down', 'X1 DpadDown', 'X1 LStickDown', 'J1 POV1D'},
	Left = {'Left', 'X1 DpadLeft', 'X1 LStickLeft', 'J1 POV1L'}, Right = {'Right', 'X1 DpadRight', 'X1 LStickRight', 'J1 POV1R'},
	A = {'Z', 'X1 X', 'J1 B1'}, B = {'X', 'X1 A', 'J1 B2'}, C = {'C', 'X1 Y', 'J1 B4'}, Start = {'Enter', 'X1 Start', 'J1 B10'},
	X = {'A', 'X1 B', 'J1 B3'}, Y = {'S', 'X1 LeftShoulder', 'J1 B5'}, Z = {'D', 'X1 RightShoulder', 'J1 B6'}, Mode = {'E', 'X1 Back', 'J1 B9'},
}
pcall(function()
	luanet.load_assembly('mscorlib')
	local base = tostring(luanet.import_type('System.AppDomain').CurrentDomain.BaseDirectory)
	local f = io.open(base .. 'config.ini', 'r')
	if not f then return end
	local text = f:read('a'); f:close()
	local at = text:find('"GPGX Genesis Controller": {%s*"P1')
	if not at then return end
	local block = text:sub(at, (text:find('}', at, true) or #text))
	local found = 0
	for btn, list in block:gmatch('"P1 (%w+)": "(.-)"') do
		if PAD[btn] then
			local names = {}
			for n in list:gmatch('[^,]+') do names[#names + 1] = n:match('^%s*(.-)%s*$') end
			PAD[btn] = names
			found = found + 1
		end
	end
	note('Read ' .. found .. ' Genesis pad buttons from BizHawk settings')
end)
-- Inputs the game itself uses; mod controls may not be put on these.
local GAME_USED = {}
for _, b in ipairs({'Up', 'Down', 'Left', 'Right', 'A', 'B', 'C', 'Start'}) do
	for _, n in ipairs(PAD[b]) do GAME_USED[n] = b end
end
do
	local parts = {}
	for _, b in ipairs({'A', 'B', 'C', 'Start'}) do parts[#parts + 1] = b .. ' = ' .. table.concat(PAD[b], ', ') end
	note('Genesis buttons: ' .. table.concat(parts, '; '))
end

local ACTIONS = {
	{id = 'repeat', name = 'Repeat last speech', key = 'R', pad = 'X1 LeftShoulder'},
	{id = 'reread', name = 'Read the current message again', key = 'T', pad = 'X1 B'},
	{id = 'menu', name = 'Read the whole menu', key = 'M', pad = 'none'},
	{id = 'life', name = 'Life and targets, or where things are in a dark room', key = 'L', pad = 'X1 RightShoulder'},
	{id = 'voice', name = 'Target speech on or off', key = 'V', pad = 'none'},
	{id = 'beeps', name = 'Target sounds on or off', key = 'B', pad = 'none'},
	{id = 'aim', name = 'Aim assist on or off', key = 'G', pad = 'none'},
	{id = 'stop', name = 'Stop speech', key = 'Ctrl', pad = 'none'},
	{id = 'help', name = 'Help', key = 'K', pad = 'none'},
	{id = 'settings', name = 'Open mod settings', key = 'O', pad = 'X1 Back'},
}
local BIND = {key = {}, pad = {}}
local function load_bindings()
	for _, act in ipairs(ACTIONS) do
		BIND.key[act.id] = settings['key.' .. act.id] or act.key
		BIND.pad[act.id] = settings['pad.' .. act.id] or act.pad
	end
end
load_bindings()
-- Xbox controller buttons as BizHawk names them, in plain words.
local XBOX_NAMES = {A = 'A button', B = 'B button', X = 'X button', Y = 'Y button', Start = 'Start', Back = 'Back',
	LeftShoulder = 'left bumper', RightShoulder = 'right bumper', LeftTrigger = 'left trigger', RightTrigger = 'right trigger',
	LeftThumb = 'left stick click', RightThumb = 'right stick click', DpadUp = 'D pad up', DpadDown = 'D pad down',
	DpadLeft = 'D pad left', DpadRight = 'D pad right', Guide = 'Guide'}
local function bind_name(kind, id)
	local b = BIND[kind][id]
	if not b or b == 'none' or b == '' then return 'not set' end
	if kind == 'key' and b == 'Ctrl' then return 'Control' end
	local x = b:match('^X%d+ (.+)$')
	if x then return XBOX_NAMES[x] or x end
	return (b:gsub('^J%d+ ', 'joystick '))
end
-- Where a Genesis button is on this player's keyboard and controller, for example
-- "Z or X button", read from BizHawk's own settings.
local function genesis_where(btn)
	local keys, pads, sticks = {}, {}, {}
	for _, n in ipairs(PAD[btn] or {}) do
		local x = n:match('^X%d+ (.+)$')
		if x then pads[#pads + 1] = XBOX_NAMES[x] or x
		elseif n:match('^J%d+ ') then sticks[#sticks + 1] = (n:gsub('^J%d+ ', 'joystick '))
		elseif n ~= '' then keys[#keys + 1] = n end
	end
	local all = {}
	for _, list in ipairs({keys, pads}) do for _, v in ipairs(list) do all[#all + 1] = v end end
	if #pads == 0 then for _, v in ipairs(sticks) do all[#all + 1] = v end end
	if #all == 0 then return nil end
	return table.concat(all, ' or ')
end
A.genesis_where = genesis_where
local function action_by_id(id) for _, a in ipairs(ACTIONS) do if a.id == id then return a end end end

local function help_text()
	local parts = {'Snatcher access keys.'}
	for _, act in ipairs(ACTIONS) do
		local k, pd = bind_name('key', act.id), bind_name('pad', act.id)
		local where = {}
		if k ~= 'not set' then where[#where + 1] = k end
		if pd ~= 'not set' then where[#where + 1] = pd .. ' on the controller' end
		if #where > 0 then parts[#parts + 1] = act.name .. ': ' .. table.concat(where, ' or ') .. '.' end
	end
	parts[#parts + 1] = 'Mod settings is also at the end of the Metal Gear menu and the title screen menu.'
	return table.concat(parts, ' ')
end

-- Raw input from BizHawk: keyboard keys and controller buttons by name, before the mod's own
-- button blocking, so the mod menu can be used while the game is kept from seeing the presses.
local host, hostOld = {}, {}
local function fresh(name) return host[name] and not hostOld[name] end
local function pad_fresh(btn)
	for _, n in ipairs(PAD[btn] or {}) do if fresh(n) then return true end end
	return false
end
local function pad_held(btn)
	for _, n in ipairs(PAD[btn] or {}) do if host[n] then return true end end
	return false
end
local function select_button() return BTN[0xF0][u8(0x78BA) + 1] or 'C' end
local function cancel_button() return BTN[0xEE][u8(0x78BA) + 1] or 'B' end
function A.light_intro()
	local where = {}
	local k, pd = bind_name('key', 'life'), bind_name('pad', 'life')
	if k ~= 'not set' then where[#where + 1] = k end
	if pd ~= 'not set' then where[#where + 1] = pd .. ' on the controller' end
	return 'Light on. Hold ' .. cancel_button() .. ' with the direction pad to move the beam; the mod says what it is on.'
		.. (#where > 0 and (' ' .. table.concat(where, ' or ') .. ' says where things are.') or '')
end
-- Start, or any face button except the one Options makes cancel.
local function confirm_fresh()
	if pad_fresh('Start') then return true end
	local cancel = cancel_button()
	for _, b in ipairs({'A', 'B', 'C'}) do
		if b ~= cancel and pad_fresh(b) then return true end
	end
	return false
end

local function do_action(id)
	if id == 'repeat' then say(last_said)
	elseif id == 'reread' then
		-- Words drawn as pictures (the disk, titles) are repeated while they are still on screen.
		local cap = nil
		if prev.captionText and u8(0x788D) ~= 1 then
			local ok, fp = pcall(caption_fingerprint)
			if ok and fp == prev.caption then cap = prev.captionText end
		end
		if cap then say(cap); return end
		if u8(0x9740) ~= 0 then
			local page = read_page(u16(0x97D0), u16(0x9746), true)
			last_message = with_notes(page or read_message())
		end
		say(last_message ~= '' and last_message or 'No message yet.')
	elseif id == 'menu' then
		if A.screenValue then say(A.screenValue)
		elseif u8(0x788D) == 1 then
			local items = menu_items()
			local sel = items and menu_index(items)
			if items then say('Menu: ' .. table.concat(items, ', ') .. '.' .. (sel and (' Selected: ' .. items[sel + 1] .. '.') or ''))
			else say('No menu.') end
		else say('No menu on screen.') end
	elseif id == 'life' then say(A.targets())
	elseif id == 'voice' then A.voice = not A.voice; save_settings(); say(A.voice and 'Target speech on.' or 'Target speech off.')
	elseif id == 'beeps' then
		A.beeps = not A.beeps; save_settings()
		say(audio and (A.beeps and 'Target sounds on.' or 'Target sounds off.') or 'Target sounds are unavailable.')
	elseif id == 'aim' then A.aim = not A.aim; save_settings(); say(A.aim and 'Aim assist on.' or 'Aim assist off.')
	elseif id == 'stop' then stop_speech()
	elseif id == 'help' then say(help_text())
	elseif id == 'settings' then A.open_settings() end
end

local function controls()
	-- BizHawk names modifiers differently between versions, so match by name.
	local mod, newctrl = false, false
	for k, v in pairs(host) do
		if v and type(k) == 'string' and not k:find('^[XJ]%d+ ') then
			local n = k:lower()
			if n:find('ctrl') or n:find('control') then
				mod = true
				if not hostOld[k] then newctrl = true end
			elseif n:find('alt') or n:find('shift') then mod = true end
		end
	end
	for _, act in ipairs(ACTIONS) do
		local k, pd = BIND.key[act.id], BIND.pad[act.id]
		local hit = false
		if k == 'Ctrl' then hit = newctrl
		elseif k and k ~= 'none' and not mod and fresh(k) then hit = true end
		if pd and pd ~= 'none' and fresh(pd) then hit = true end
		if hit then do_action(act.id); return end
	end
end

-- Mod settings menu -----------------------------------------------------------------------
-- While it is open (or "Mod settings" is highlighted in a game menu) every Genesis button is
-- held off, so the game ignores the presses the mod menu uses.
local ALL_OFF = {}
for _, b in ipairs({'Up', 'Down', 'Left', 'Right', 'A', 'B', 'C', 'Start', 'X', 'Y', 'Z', 'Mode'}) do ALL_OFF['P1 ' .. b] = false end
local ov = nil            -- the open mod menu: {stack = {{build = fn, cur = n}, ...}, capture = ...}
local entry = nil         -- "Mod settings" highlighted at the end of a game menu: {kind, count}
local inject = nil        -- {button, frames}: a press passed on to the game after leaving the entry
local holdOff = false     -- keep buttons off after the mod menu closes until they are let go

local function onoff(v) return v and 'on' or 'off' end
local function percent(v) return v == 0 and 'off' or (v .. ' percent') end
local VOL_PREVIEW = {enemy = function() audio.play('enemy', 4) end, civilian = function() audio.play('civilian', 4) end,
	effects = function() audio.hit() end}

local menu_main, menu_audio, menu_controls, menu_bindings
local function volume_item(label, key)
	local function change(d)
		local v = math.max(0, math.min(100, A.vol[key] + d))
		if v == A.vol[key] then say(label .. ', ' .. percent(v)); return end
		A.vol[key] = v
		save_settings()
		build_audio()
		say(label .. ', ' .. percent(v))
		if audio and v > 0 then pcall(VOL_PREVIEW[key]) end
	end
	return {label = function() return label .. ', ' .. percent(A.vol[key]) .. '. Left and right change it' end,
		left = function() change(-10) end, right = function() change(10) end,
		select = function() if audio and A.vol[key] > 0 then pcall(VOL_PREVIEW[key]) end end}
end
local function toggle_item(label, field)
	local function flip() A[field] = not A[field]; save_settings(); say(label .. ', ' .. onoff(A[field])) end
	return {label = function() return label .. ', ' .. onoff(A[field]) end, select = flip, left = flip, right = flip}
end
local announce_level
local function push(build, quiet)
	ov.stack[#ov.stack + 1] = {build = build, cur = 1}
	if not quiet then announce_level() end
end
local function back_item() return {label = function() return 'Back' end, select = function() A.menu_back() end} end

function menu_main()
	return 'Mod settings', {
		{label = function() return 'Audio settings' end, select = function() push(menu_audio) end},
		{label = function() return 'Controls' end, select = function() push(menu_controls) end},
		toggle_item('Aim assist', 'aim'),
		toggle_item('Target speech', 'voice'),
		toggle_item('Target sounds', 'beeps'),
		{label = function() return 'Close mod settings' end, select = function() A.close_settings() end},
	}
end
function menu_audio()
	return 'Audio settings', {
		volume_item('Enemy beeps', 'enemy'),
		volume_item('Civilian warning sound', 'civilian'),
		volume_item('Hit and kill sounds', 'effects'),
		back_item(),
	}
end
function menu_controls()
	return 'Controls', {
		{label = function() return 'Keyboard keys' end, select = function() push(menu_bindings('key')) end},
		{label = function() return 'Controller buttons' end, select = function() push(menu_bindings('pad')) end},
		{label = function() return 'Reset all controls to defaults' end, select = function()
			for _, act in ipairs(ACTIONS) do settings['key.' .. act.id] = nil; settings['pad.' .. act.id] = nil end
			load_bindings(); save_settings(); say('Controls reset to defaults.')
		end},
		back_item(),
	}
end
function menu_bindings(kind)
	return function()
		local items = {}
		for _, act in ipairs(ACTIONS) do
			items[#items + 1] = {
				label = function() return act.name .. ', ' .. bind_name(kind, act.id) end,
				select = function()
					ov.capture = {kind = kind, id = act.id}
					if kind == 'key' then
						say('Press the new key for ' .. act.name .. '. Escape cancels.')
					else
						say('Press the new controller button for ' .. act.name .. '. Use a button the game does not use, ' ..
							'like a shoulder button, Back, or a stick click. Escape or ' .. cancel_button() .. ' cancels.')
					end
				end,
				left = function()
					BIND[kind][act.id] = 'none'; settings[kind .. '.' .. act.id] = 'none'; save_settings()
					say(act.name .. ' cleared.')
				end,
			}
		end
		items[#items + 1] = back_item()
		return kind == 'key' and 'Keyboard keys. Choose an action and press its new key. Left clears it' or
			'Controller buttons. Choose an action and press its new button. Left clears it', items
	end
end

local function current_items()
	local level = ov.stack[#ov.stack]
	local title, items = level.build()
	return level, title, items
end
local function item_line(level, items)
	return items[level.cur].label() .. ', ' .. level.cur .. ' of ' .. #items
end
function announce_level()
	local level, title, items = current_items()
	if level.cur > #items then level.cur = #items end
	say(title .. '. ' .. item_line(level, items))
end
function A.open_settings()
	if u8(0x78E9) ~= 0 then say('Mod settings cannot open during a shooting scene.'); return end
	if ov then return end
	ov = {stack = {}}
	push(menu_main)
end
function A.close_settings()
	ov = nil
	holdOff = true
	if entry then say('Mod settings, ' .. entry.count .. ' of ' .. entry.count)
	else say('Mod settings closed.') end
end
function A.menu_back()
	if #ov.stack <= 1 then A.close_settings(); return end
	ov.stack[#ov.stack] = nil
	announce_level()
end

local function capture_input()
	local c = ov.capture
	if fresh('Escape') or (c.kind == 'pad' and pad_fresh(cancel_button())) then
		ov.capture = nil; say('Cancelled. ' .. action_by_id(c.id).name .. ' stays ' .. bind_name(c.kind, c.id) .. '.'); return
	end
	for name, down in pairs(host) do
		if down and not hostOld[name] and type(name) == 'string' then
			local isPad = name:find('^[XJ]%d+ ') ~= nil
			if (c.kind == 'pad') == isPad and not name:find('Mouse') then
				if GAME_USED[name] then
					local shown = name
					if isPad then local x = name:match('^X%d+ (.+)$'); shown = x and (XBOX_NAMES[x] or x) or name end
					say(shown .. ' is used by the game. Choose another, or press Escape to cancel.')
					return
				end
				-- A key can only do one thing, so take it off any other action first.
				for _, act in ipairs(ACTIONS) do
					if act.id ~= c.id and BIND[c.kind][act.id] == name then
						BIND[c.kind][act.id] = 'none'; settings[c.kind .. '.' .. act.id] = 'none'
					end
				end
				BIND[c.kind][c.id] = name; settings[c.kind .. '.' .. c.id] = name
				save_settings()
				ov.capture = nil
				say(action_by_id(c.id).name .. ' is now ' .. bind_name(c.kind, c.id) .. '.')
				return
			end
		end
	end
end

local function settings_menu_input()
	if ov.capture then capture_input(); return end
	-- Repeat and stop speech still work in the mod menu.
	for _, id in ipairs({'repeat', 'stop'}) do
		local k, pd = BIND.key[id], BIND.pad[id]
		local hit = (pd and pd ~= 'none' and fresh(pd)) or (k and k ~= 'none' and k ~= 'Ctrl' and fresh(k))
		if k == 'Ctrl' then
			for name, down in pairs(host) do
				if down and not hostOld[name] and type(name) == 'string' and name:lower():find('ctrl') then hit = true end
			end
		end
		if hit then do_action(id); return end
	end
	local level, _, items = current_items()
	local item = items[level.cur]
	if pad_fresh('Up') then
		level.cur = level.cur > 1 and level.cur - 1 or #items
		say(item_line(level, items))
	elseif pad_fresh('Down') then
		level.cur = level.cur < #items and level.cur + 1 or 1
		say(item_line(level, items))
	elseif pad_fresh('Left') then
		if item.left then item.left() end
	elseif pad_fresh('Right') then
		if item.right then item.right() end
	elseif confirm_fresh() then
		if item.select then item.select() end
	elseif pad_fresh(cancel_button()) or fresh('Escape') then
		A.menu_back()
	end
end

-- "Mod settings" as an extra choice after the last item of the Metal Gear menu and of the
-- title screen menu. Down on the game's last item moves onto it instead of wrapping round.
local function entry_context()
	if A.keyboardActive or u8(0x78E9) ~= 0 then return nil end
	if boot_module() and u8(0x7897) == 9 then
		local c = u8(0x7F79)
		local hasSave = c == 1 or c == 3
		return {kind = 'title', count = hasSave and 3 or 2, onLast = (not hasSave) or c == 1}
	end
	if u8(0x788D) == 1 then
		local items = menu_items()
		if items then
			for _, it in ipairs(items) do
				if it == 'Videophone' then
					local cur = menu_index(items)
					return {kind = 'metal gear', count = #items + 1, onLast = cur == #items - 1}
				end
			end
		end
	end
	return nil
end
function A.mod_entry_count()
	local ctx = entry_context()
	return ctx and ctx.count or nil
end

local function mod_menu_tick()
	host = input.get() or {}
	local block = false
	local ctx = nil
	if ov then
		settings_menu_input()
		block = true
	else
		ctx = entry_context()
		-- The game redraws its menu now and then, so the menu can briefly look absent; only a
		-- different menu, or no menu for a while, ends the entry.
		if entry then
			if ctx and ctx.kind ~= entry.kind then
				note('Mod settings entry: left, the game changed to another menu'); entry = nil
			elseif not ctx then
				entry.lost = (entry.lost or 0) + 1
				if entry.lost > 30 then note('Mod settings entry: left, the menu closed'); entry = nil end
			else
				entry.lost = 0
			end
		end
		if entry then
			block = true
			local pressed = {}
			for b in pairs(PAD) do if pad_fresh(b) then pressed[#pressed + 1] = b end end
			if #pressed > 0 then note('Mod settings entry: pressed ' .. table.concat(pressed, ' ')) end
			if pad_fresh('Up') then
				-- Back to the game's last item: read it again ('' makes the title screen say it at once).
				entry = nil; holdOff = true
				prev.cursor = nil; prev.screenValue = ''
			elseif pad_fresh('Down') then
				-- Wrap round to the game's first item, as the game itself would.
				entry = nil; holdOff = true; inject = {button = 'P1 Down', frames = 2}
				prev.cursor = nil; prev.screenValue = ''
			elseif confirm_fresh() then
				-- Any of the buttons that confirm opens it, whichever one a player's controller puts
				-- under their thumb.
				note('Mod settings entry: opened')
				A.open_settings()
			elseif pad_fresh(cancel_button()) then
				note('Mod settings entry: cancelled')
				entry = nil; holdOff = true
				if ctx.kind == 'metal gear' then inject = {button = 'P1 ' .. cancel_button(), frames = 2} end
			end
		elseif ctx and ctx.onLast and A.entryArmed then
			-- A.entryArmed says the cursor was already on the last item on the frame before: the
			-- game sees a press on the same frame the mod does, so Down from the item above
			-- must not count as Down on the last item.
			if pad_fresh('Down') then
				note('Mod settings entry: highlighted in the ' .. ctx.kind .. ' menu')
				entry = {kind = ctx.kind, count = ctx.count}
				block = true
				say('Mod settings, ' .. ctx.count .. ' of ' .. ctx.count .. '. Press ' .. select_button() .. ' to open.')
			end
		end
		if not entry and ctx and ctx.onLast then
			joypad.set({['P1 Down'] = false})   -- stop the game wrapping round to the top
		end
		if not block then controls() end
	end
	A.modMenuOpen = ov ~= nil or entry ~= nil
	local armCtx = (not ov and not entry) and ctx or nil
	A.armCount = (armCtx ~= nil and armCtx.onLast) and (A.armCount or 0) + 1 or 0
	A.entryArmed = A.armCount >= 3
	if holdOff then
		local any = false
		for b in pairs(PAD) do if pad_held(b) then any = true end end
		if any then block = true else holdOff = false end
	end
	if block then joypad.set(ALL_OFF) end
	if inject then
		joypad.set({[inject.button] = true})
		inject.frames = inject.frames - 1
		if inject.frames <= 0 then inject = nil end
	end
	hostOld = host
end

-- Main loop ----------------------------------------------------------------------------

-- Name keyboard (Jordan's ID file) -------------------------------------------------------
-- The highlighted key is drawn with sprites using tile 0x184 (the first one of size 5 is the
-- cursor itself). Its height gives the row (0x120, 0x130, 0x140) and its X position the key:
-- letters are 16 pixels apart from 0x96, and the bottom row has - . ' delete space OK.
local KB_ROWS = {[0x120] = 'ABCDEFGHIJKLM', [0x130] = 'NOPQRSTUVWXYZ'}
local kb = {index = nil, scanAt = 0, key = nil, name = '', active = false}
local function vu16(a) return memory.read_u16_be(a, 'VRAM') end
-- What key a cursor sprite at table entry e is on, from its place on screen.
local function kb_sprite_key(e)
	local a = 0xFE00 + e * 8
	local y, x = vu16(a) % 0x400, vu16(a + 6) % 0x200
	local row = KB_ROWS[y]
	if row then
		local col = math.floor((x - 0x96 + 8) / 16)
		if col >= 0 and col < 13 then return row:sub(col + 1, col + 1) end
		return nil
	elseif y == 0x140 then
		if x < 0x9E then return '-'
		elseif x < 0xAE then return '.'
		elseif x < 0xBE then return "'"
		elseif x < 0xF6 then return 'delete'
		elseif x < 0x12A then return 'space'
		else return 'OK' end
	end
	return nil
end
-- The game's own idea of the key under the cursor: every keyboard (and the videophone pad) is
-- a layout table pointed to by 0x79F6, and 0x97F0 is the cursor's place in it. Codes 9 and 8
-- are delete and OK.
local RAM_KEYS = {[9] = 'delete', [8] = 'OK', [0x20] = 'space'}
local function kb_ram_key()
	local ptr = memory.read_u32_be(0x79F6, D)
	if ptr <= 0 or ptr >= 0x80000 then return nil end
	local c = u8(ptr + u8(0x97F0))
	return RAM_KEYS[c] or ((c > 0x20 and c < 0x7F) and string.char(c) or nil)
end
local function kb_entry_ok(e)
	local a = 0xFE00 + e * 8
	if memory.read_u8(a + 2, 'VRAM') ~= 0x05 then return false end
	-- Jordan's keyboard draws its cursor with tile 0x184; the one at Gibson's house uses 0x504.
	local tile = vu16(a + 4) % 0x800
	if tile == 0x184 or tile == 0x504 then return true end
	-- Other keyboards (Napoleon's at Outer Heaven) load the cursor elsewhere, so any 16 by 16
	-- sprite on a key counts when the game agrees that is the key the cursor is on.
	local k = kb_sprite_key(e)
	return k ~= nil and k == kb_ram_key()
end
local function kb_find()
	for e = 0, 63 do   -- the sprite table at 0xFE00 runs to the end of VRAM
		if kb_entry_ok(e) then return e end
	end
	return nil
end
local function kb_key()
	if not vramOK then return nil end
	-- The cursor is drawn twice: the first sprite moves at once and a second, later in the
	-- table, trails behind it. So the first match in the table is always used, looked for
	-- every frame while the keyboard is up (otherwise only every 20 frames).
	if not kb.active then
		if A.frame < kb.scanAt then return nil end
		kb.scanAt = A.frame + 20
	end
	kb.index = kb_find()
	if not kb.index then return nil end
	local a = 0xFE00 + kb.index * 8
	-- Napoleon's password keyboard on the videophone (0x9719 is 12) uses Jordan's cursor too.
	kb.phone = u8(0x9719) == 12
	kb.jordan = (vu16(a + 4) % 0x800) == 0x184 and not kb.phone
	return kb_sprite_key(kb.index)
end
local KEY_NAMES = {['-'] = 'dash', ['.'] = 'full stop', ["'"] = 'apostrophe', delete = 'delete', space = 'space', OK = 'OK, search'}
local function on_jordan() return kb.jordan end
local function key_name(k)
	if k == 'OK' and not on_jordan() then return 'OK' end
	return KEY_NAMES[k] or k
end
local function entered(name)
	if on_jordan() then return name == '' and 'Searching.' or ('Searching for ' .. name .. '.') end
	return name == '' and 'Entered.' or ('Entered ' .. name .. '.')
end
local function name_entry()
	-- Not during a shooting scene or on the videophone keypad, which have their own cursors.
	if u8(0x9740) ~= 0 then kb.clearSince = nil elseif not kb.clearSince then kb.clearSince = A.frame end
	local k = nil
	if u8(0x78E9) == 0 and not ((u8(0x9719) == 10 or u8(0x9719) == 13) and u8(0x97F1) == 6) then k = kb_key() end
	if not k then
		if kb.active and A.frame - (kb.seen or 0) > 40 then kb.active = false; kb.key = nil end
		if kb.active then A.keyboardActive = true end
		return
	end
	-- The cursor's sprite can linger behind a message (a search result), so the keyboard only
	-- starts while no text box is showing.
	if not kb.active then
		-- Jordan's keyboard is known to be up when its name index shows (the mod sees it as a menu
		-- starting "Abcde"); the other keyboards (Gibson's house, Napoleon's password) once no text
		-- has shown for a moment.
		local index = A.kbIndexAt and A.frame - A.kbIndexAt <= 2
		local ready
		if kb.jordan then ready = index
		else ready = kb.clearSince and A.frame - kb.clearSince >= 15 end
		if not ready then return end
	end
	kb.seen = A.frame
	A.keyboardActive = true
	local sel = BTN[0xF0][u8(0x78BA) + 1] or 'C'
	if not kb.active then
		kb.active, kb.name, kb.key, kb.count = true, '', k, nil
		-- A button already held (the press that closed the last message) is not a key press.
		local ok, pad = pcall(joypad.getimmediate)
		kb.selDown = ok and type(pad) == 'table' and pad['P1 ' .. sel] and true or false
		kb.startDown = ok and type(pad) == 'table' and pad['P1 Start'] and true or false
		kb.paused = false
		if on_jordan() then
			say('Name keyboard. Up and down change rows, left and right move along them. Press ' .. sel .. ' to type the highlighted key, then choose OK. ' .. key_name(k))
		else
			say('Keyboard. Up and down change rows, left and right move along them. Press ' .. sel .. ' to type the highlighted key, and Start when your answer is complete. ' .. key_name(k))
		end
		return
	end
	if k ~= kb.key then
		kb.key = k
		-- The game puts the cursor back on A when it searches; that is not a move to announce.
		if u8(0x9740) == 0 then
			kb.paused = false
			say(key_name(k))
		end
	end
	-- A text box opening means the game is showing something (it searches by itself once a
	-- whole name on file has been typed): the select button now turns its pages, so nothing
	-- counts as typed until the cursor moves again.
	local st = u8(0x9740)
	if st == 2 or st == 3 then
		kb.paused = true
	end
	-- What has been typed is read from the game: 0x97F2 holds how many characters, and the
	-- characters themselves start at 0x9759 (the number pad uses the same place).
	local n = u8(0x97F2)
	local name = kb.name
	if n <= 20 then
		local t = {}
		if n > 0 then
			local b = memory.read_bytes_as_array(0x9759, n, D)
			for i = 1, n do
				local c = b[i]
				-- The game counts a new character a frame before it writes it: wait for it.
				if c < 0x20 or c >= 0x7F then n = kb.count or 0; t = nil; break end
				t[#t + 1] = string.char(c)
			end
		end
		if t then name = table.concat(t) end
	else
		n = kb.count or 0
	end
	local ok, pad = pcall(joypad.getimmediate)
	local down = ok and type(pad) == 'table' and pad['P1 ' .. sel] and true or false
	local startDown = ok and type(pad) == 'table' and pad['P1 Start'] and true or false
	if kb.count == nil then kb.count = n end
	-- The game writes a new character over a few frames (sometimes a space first), so a change
	-- is read three frames after it is first seen.
	if n ~= kb.count and not kb.changeAt then kb.changeAt = A.frame + 3 end
	if kb.changeAt and A.frame < kb.changeAt then
		kb.startDown, kb.selDown = startDown, down
		return
	end
	kb.changeAt = nil
	if u8(0x9740) == 0 and not kb.paused and n ~= kb.count then
		local label = on_jordan() and 'Name' or 'Answer'
		if n > kb.count then
			local last = name:sub(-1)
			say((last == ' ' and 'space' or last) .. ' typed. ' .. label .. ': ' .. name)
		else
			say('Deleted. ' .. (n == 0 and (label .. ' is empty.') or (label .. ': ' .. name)))
		end
	end
	kb.count, kb.name = n, name
	-- Start, or the select button on OK, finishes the name.
	if not kb.paused and ((startDown and not kb.startDown) or (down and not kb.selDown and k == 'OK')) then
		say(entered(kb.name))
		-- The same button then moves the result messages on, so nothing counts as typed until
		-- the cursor moves again.
		kb.paused = true
	end
	kb.startDown = startDown
	kb.selDown = down
end

function A.tick()
	A.frame = A.frame + 1
	A.screenValue = nil
	A.keyboardActive = false
	name_entry()
	mod_menu_tick()
	system_screens()
	phone()
	captions()
	dialogue()
	menus()
	flashlight()
	shooting()
end

function A.shutdown()
	if audio then pcall(audio.close); audio = nil end
	if sapi then pcall(function() sapi:SpeakAsyncCancelAll(); sapi:Dispose() end); sapi = nil end
	if log then log:close(); log = nil end
	if dbg then dbg:close(); dbg = nil end
end

local function reset_state()
	prev = {}; menuKey = nil; menuCacheKey = nil; lastMapHash = nil; shot = {active = false, cells = {}, born = {}, life = nil}
end
A.hooks[#A.hooks + 1] = event.onloadstate(reset_state, 'Snatcher access state reset')
A.hooks[#A.hooks + 1] = event.onexit(function() A.shutdown() end, 'Snatcher access cleanup')

say('Snatcher access version ' .. A.version .. ' ready. Press ' .. bind_name('key', 'help') .. ' for help.')
if SNATCHER_NO_LOOP then return A end
while true do
	local ok, err = pcall(A.tick)
	if not ok then
		say('Snatcher access stopped because of an error: ' .. tostring(err))
		A.shutdown()
		break
	end
	emu.frameadvance()
end
