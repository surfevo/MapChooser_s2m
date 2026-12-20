/**
 * vim: set ts=4 sw=4 tw=99 noet:
 * =============================================================================
 * MapChooser_s2m
 * Copyright (C) 2026 Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl.
 * =============================================================================
 *
 * This program is free software; you can redistribute it and/or modify it under
 * the terms of the GNU General Public License, version 3.0, as published by the
 * Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more
 * details.
 *
 * You should have received a copy of the GNU General Public License along with
 * this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * As a special exception, Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl gives
 * you permission to link the code of this program (as well as its derivative
 * works) to "Counter-Strike 2," "Source 2," "Steam," and any Game MODs or
 * server software running on software by Valve Corporation. You must obey the
 * GNU General Public License in all respects for all other code used.
 *
 * Additionally, this exception applies to all derivative works unless
 * otherwise stated in LICENSE.txt.
 *
 * Authors:
 *   - Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl
 *
 * Project: MapChooser_s2m
 */

/*
 * Map voting on Source2Mod, in SourcePawn: what SourceMod's mapchooser,
 * rockthevote, nominations and nextmap do, in one plugin.
 *
 *   the end-of-map vote  -> a CenterHtmlMenu for every player, opened when the
 *                           match is close to mp_timelimit / mp_maxrounds;
 *                           the winner becomes the next map (SetNextMap) or
 *                           extends the match
 *   rtv / rockthevote    -> enough players ask, and the vote runs now; the
 *                           map changes when the config says (ChangeTime)
 *   nominate [map]       -> a map of the list goes into the next vote
 *   nextmap, timeleft    -> what comes next and when
 *   mapvote, setnextmap  -> for admins (permissions mapchooser.vote,
 *                           mapchooser.setnextmap)
 *
 * The maps come from the core's map lists (configs/maplists.json), the list
 * named in the config; the map change is the core's too, so a Workshop map
 * works the same as an installed one. Bots never vote and do not count.
 */

#include <source2mod/api>
#undef REQUIRE_PLUGIN
#include <customhudmanager>
#define REQUIRE_PLUGIN

// Generated from plugin-metadata.json by tools/version_gen.py.
#include "version_gen"

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
	name = PLUGIN_DISPLAY_NAME,
	author = PLUGIN_AUTHOR,
	description = PLUGIN_DESCRIPTION,
	version = PLUGIN_FULL_VERSION,
	url = PLUGIN_URL
};

// A vote menu fits one page: options 1-6, then the navigation keys. Up to
// five maps leaves room for "Extend".
#define MAX_VOTE_MAPS 5
#define MAX_PLAYERS 64

// The option data of "Extend" in the vote menu; maps are 0..n-1.
#define VOTE_EXTEND -2
#define NO_VOTE -1

// Why a vote runs: the end of the match comes closer, rock the vote passed,
// an admin started it.
enum VoteReason
{
	Vote_MapEnd,
	Vote_Rtv,
	Vote_Admin
};

// When the map changes after rock the vote passed (the config's ChangeTime).
enum ChangeTime
{
	Change_Instant,
	Change_RoundEnd,
	Change_MapEnd
};

/* ============================================================================
 *   Config (configs/map_chooser/config.json)
 * ========================================================================== */

enum struct Settings
{
	char mapList[64];

	int voteMaps;
	int voteDuration;
	int startSecondsLeft;
	int startRoundsLeft;
	int excludeRecent;

	bool extendEnabled;
	int maxExtends;
	int extendMinutes;
	int extendRounds;

	bool rtvEnabled;
	float rtvRatio;
	int rtvMinPlayers;
	int rtvInitialDelay;
	ChangeTime rtvChangeTime;

	bool nominationsEnabled;
	bool hudEnabled;        // master toggle for CustomhudManager integration
	bool hudVoteMenu;       // use Panorama HUD for end-of-map / RTV vote menu
	bool hudNominateMenu;   // use Panorama HUD for !nominate menu
	bool hudTimer;          // show live map vote countdown timer
	bool hudToasts;         // show RTV / vote cast toasts
	bool hudAnnouncements;  // show next map / extended banner
}

Settings g_Settings;

/* ============================================================================
 *   State, all of it for the running map (reset in Source2Mod_OnLevelInit)
 * ========================================================================== */

// One player's part in it. A slot changes hands: the user id says whose the
// entry is (see FindPlayer).
enum struct PlayerState
{
	bool occupied;
	int userId;
	bool rtv;
	int vote;   // the option picked in the running vote, NO_VOTE for none

	void Open(int newUserId)
	{
		this.occupied = true;
		this.userId = newUserId;
		this.rtv = false;
		this.vote = NO_VOTE;
	}
}

PlayerState g_Players[MAX_PLAYERS];

// The maps of the configured list, read at every map start and config change.
ArrayList g_MapList;

// Nominated maps and who nominated each (user ids), in the order they came.
ArrayList g_Nominations;
ArrayList g_NominationOwners;

// The running vote: its menu, the maps on it, why it runs, its end timer.
CenterHtmlMenu g_VoteMenu;
CustomHudMenu g_VoteHudMenu;
CustomHudMenu g_NomHudMenu[MAX_PLAYERS];
bool g_HudLoaded;
int g_VoteSecondsLeft;
Source2ModTimer g_VoteTickTimer;
bool g_VoteTickRunning;
ArrayList g_VoteMaps;
VoteReason g_VoteReason;
Source2ModTimer g_VoteTimer;
bool g_VoteInProgress;

bool g_NextMapDecided;     // the vote picked one, or an admin set it
bool g_RtvPassed;
bool g_ChangeAtRoundEnd;
int g_Extends;
float g_MapStartedAt;      // engine time, for the RTV initial delay

ConVar g_CvarTimelimit;
ConVar g_CvarMaxrounds;

public void OnPluginStart()
{
	Source2ModTranslations.LoadPhraseFile("map_chooser.phrases");

	g_MapList = new ArrayList(PLATFORM_MAX_PATH);
	g_Nominations = new ArrayList(PLATFORM_MAX_PATH);
	g_NominationOwners = new ArrayList();
	g_VoteMaps = new ArrayList(PLATFORM_MAX_PATH);

	RegisterConfig();

	g_CvarTimelimit = CConVarRef.Find("mp_timelimit");
	g_CvarMaxrounds = CConVarRef.Find("mp_maxrounds");

	Source2ModCommands.RegisterConCommand("rtv", Cmd_Rtv);
	Source2ModCommands.RegisterConCommand("rockthevote", Cmd_Rtv);
	Source2ModCommands.RegisterConCommand("nominate", Cmd_Nominate);
	Source2ModCommands.RegisterConCommand("nextmap", Cmd_Nextmap);
	Source2ModCommands.RegisterConCommand("timeleft", Cmd_Timeleft);
	Source2ModCommands.RegisterConCommand("mapvote", Cmd_Mapvote, "mapchooser.vote");
	Source2ModCommands.RegisterConCommand("setnextmap", Cmd_Setnextmap, "mapchooser.setnextmap");

	Source2ModEvents.HookGameEvent("round_end", OnRoundEnd, true);
	Source2ModHooks.Hook(HookPoint_ClientDisconnect, OnClientDisconnect, true);

	// Once a second: is it time for the end-of-map vote? Repeats across map
	// changes; the map start resets what it looks at.
	Source2ModScheduler.AddTimer(1.0, Timer_Check, 0, TIMER_FLAG_REPEAT);

	g_HudLoaded = Source2ModNatives.LibraryExists("CustomHud");
	Source2ModApi.Log("[MapChooser] Loaded (CustomHud library=%s, hud=%s, voteMenu=%s, nomMenu=%s, timer=%s)", g_HudLoaded ? "present" : "absent", g_Settings.hudEnabled ? "enabled" : "disabled", g_Settings.hudVoteMenu ? "panorama" : "html", g_Settings.hudNominateMenu ? "panorama" : "html", g_Settings.hudTimer ? "on" : "off");
	ResetForMap();
}

public void OnPluginEnd()
{
	EndVoteMenu();
	for (int i = 0; i < MAX_PLAYERS; i++)
		CloseNomHudMenu(i);
}

public void OnLibraryAdded(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = true;
		Source2ModApi.Log("[MapChooser] CustomHud library detected; Panorama vote/nominate menus active");
	}
}

public void OnLibraryRemoved(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = false;
		g_VoteHudMenu = null;
		for (int i = 0; i < MAX_PLAYERS; i++)
			g_NomHudMenu[i] = null;
		Source2ModApi.Log("[MapChooser] CustomHud library removed; falling back to CenterHtmlMenu");
	}
}

bool HasHud()
{
	return g_Settings.hudEnabled && g_HudLoaded && CustomHud.IsAvailable();
}

void CloseNomHudMenu(int slot)
{
	if (slot >= 0 && slot < MAX_PLAYERS && g_NomHudMenu[slot] != null)
	{
		delete g_NomHudMenu[slot];
		g_NomHudMenu[slot] = null;
	}
}

void HideVoteTimerAll()
{
	if (!HasHud())
		return;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (IsVoter(i))
			CustomHud.HideTimer(CPlayerSlot(i));
}

void UpdateVoteTimerAll()
{
	if (!HasHud() || !g_Settings.hudTimer)
		return;
	int voters, voted;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (!IsVoter(i))
			continue;
		voters++;
		if (g_Players[i].occupied && g_Players[i].vote != NO_VOTE)
			voted++;
	}
	char timeStr[16], subStr[32];
	Source2ModApi.Format(timeStr, sizeof(timeStr), "0:%02d", g_VoteSecondsLeft > 0 ? g_VoteSecondsLeft : 0);
	Source2ModApi.Format(subStr, sizeof(subStr), "%d / %d VOTED", voted, voters);
	HudColor color = g_VoteSecondsLeft <= 5 ? HudColor_Red : HudColor_Gold;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (IsVoter(i))
			CustomHud.ShowTimer(CPlayerSlot(i), "MAP VOTE", timeStr, subStr, color);
}

public void Timer_VoteTick(any data)
{
	if (!g_VoteInProgress)
	{
		g_VoteTickRunning = false;
		return;
	}
	g_VoteSecondsLeft--;
	if (g_VoteSecondsLeft > 0)
		UpdateVoteTimerAll();
}

void RegisterConfig()
{
	Source2ModConfigDefaults defaults = new Source2ModConfigDefaults();
	defaults.AddString("MapList", "mapchooser", "The map list of configs/maplists.json to vote on (a missing one falls back to \"default\", then mapcycle.txt)");

	defaults.AddInt("/Vote/Maps", 5, "Maps in a vote, 2-5 (nominations first, the rest at random)");
	defaults.AddInt("/Vote/Duration", 20, "Seconds a vote stays open");
	defaults.AddInt("/Vote/StartSecondsLeft", 180, "The end-of-map vote starts this many seconds before mp_timelimit runs out");
	defaults.AddInt("/Vote/StartRoundsLeft", 2, "... or this many rounds before mp_maxrounds is reached");
	defaults.AddInt("/Vote/ExcludeRecent", 3, "The last this many maps are not offered or nominable");

	defaults.AddBool("/Extend/Enabled", true, "\"Extend\" in the end-of-map vote");
	defaults.AddInt("/Extend/MaxExtends", 2, "How many times one map can be extended");
	defaults.AddInt("/Extend/Minutes", 10, "Added to mp_timelimit by an extend");
	defaults.AddInt("/Extend/Rounds", 5, "Added to mp_maxrounds by an extend");

	defaults.AddBool("/RockTheVote/Enabled", true);
	defaults.AddFloat("/RockTheVote/Ratio", 0.6, "Share of the players (bots not counted) that has to say rtv");
	defaults.AddInt("/RockTheVote/MinPlayers", 1, "No rtv with fewer players than this");
	defaults.AddInt("/RockTheVote/InitialDelay", 30, "Seconds after the map start before rtv is allowed");
	defaults.AddString("/RockTheVote/ChangeTime", "round_end", "When the map changes once rtv passed: \"instant\", \"round_end\" or \"map_end\"");

	defaults.AddBool("/Nominations/Enabled", true);
	defaults.AddBool("/Hud/Enabled", true, "Enable optional CustomhudManager integration");
	defaults.AddBool("/Hud/VoteMenu", true, "Use Panorama HUD for map vote menus (false: CenterHtmlMenu)");
	defaults.AddBool("/Hud/NominateMenu", true, "Use Panorama HUD for !nominate menu (false: CenterHtmlMenu)");
	defaults.AddBool("/Hud/Timer", true, "Show live Panorama map vote countdown timer");
	defaults.AddBool("/Hud/Toasts", true, "Show RTV and vote cast Panorama toast cards");
	defaults.AddBool("/Hud/Announcements", true, "Show next map / extend Panorama announcement banners");

	// The handle lives as long as the plugin; OnConfig gets it on every reload.
	defaults.Register("config", OnConfig);
	delete defaults;
}

public void OnConfig(Source2ModConfig config, ConfigChange reason)
{
	CfgString(config, "/MapList", g_Settings.mapList, sizeof(g_Settings.mapList), "mapchooser");

	g_Settings.voteMaps = Clamp(CfgInt(config, "/Vote/Maps", 5), 2, MAX_VOTE_MAPS);
	g_Settings.voteDuration = Clamp(CfgInt(config, "/Vote/Duration", 20), 5, 120);
	g_Settings.startSecondsLeft = CfgInt(config, "/Vote/StartSecondsLeft", 180);
	g_Settings.startRoundsLeft = CfgInt(config, "/Vote/StartRoundsLeft", 2);
	g_Settings.excludeRecent = Clamp(CfgInt(config, "/Vote/ExcludeRecent", 3), 0, 32);

	g_Settings.extendEnabled = CfgBool(config, "/Extend/Enabled", true);
	g_Settings.maxExtends = CfgInt(config, "/Extend/MaxExtends", 2);
	g_Settings.extendMinutes = CfgInt(config, "/Extend/Minutes", 10);
	g_Settings.extendRounds = CfgInt(config, "/Extend/Rounds", 5);

	g_Settings.rtvEnabled = CfgBool(config, "/RockTheVote/Enabled", true);
	ISource2ModJSONValue ratio = config.Find("/RockTheVote/Ratio");
	g_Settings.rtvRatio = ratio != null ? ratio.AsFloat(0.6) : 0.6;
	if (g_Settings.rtvRatio <= 0.0 || g_Settings.rtvRatio > 1.0)
		g_Settings.rtvRatio = 0.6;
	g_Settings.rtvMinPlayers = CfgInt(config, "/RockTheVote/MinPlayers", 1);
	g_Settings.rtvInitialDelay = CfgInt(config, "/RockTheVote/InitialDelay", 30);

	char when[16];
	CfgString(config, "/RockTheVote/ChangeTime", when, sizeof(when), "round_end");
	if (Source2ModUtils.Equal(when, "instant", false))
		g_Settings.rtvChangeTime = Change_Instant;
	else if (Source2ModUtils.Equal(when, "map_end", false))
		g_Settings.rtvChangeTime = Change_MapEnd;
	else
		g_Settings.rtvChangeTime = Change_RoundEnd;

	g_Settings.nominationsEnabled = CfgBool(config, "/Nominations/Enabled", true);
	g_Settings.hudEnabled = CfgBool(config, "/Hud/Enabled", true);
	g_Settings.hudVoteMenu = CfgBool(config, "/Hud/VoteMenu", true);
	g_Settings.hudNominateMenu = CfgBool(config, "/Hud/NominateMenu", true);
	g_Settings.hudTimer = CfgBool(config, "/Hud/Timer", true);
	g_Settings.hudToasts = CfgBool(config, "/Hud/Toasts", true);
	g_Settings.hudAnnouncements = CfgBool(config, "/Hud/Announcements", true);

	// A different list counts from the next vote on.
	if (reason != ConfigChange_Loaded)
		LoadMapList();
}

// A setting the admin's file does not have comes from the defaults, but a
// value of the wrong type (a string for a number) still reads as `def`.
void CfgString(Source2ModConfig config, const char[] pointer, char[] buffer, int maxlen, const char[] def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	if (value != null)
		value.AsString(buffer, maxlen, def);
	else
		Source2ModUtils.Copy(buffer, maxlen, def);
}

int CfgInt(Source2ModConfig config, const char[] pointer, int def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsInt(def) : def;
}

bool CfgBool(Source2ModConfig config, const char[] pointer, bool def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsBool(def) : def;
}

int Clamp(int value, int lo, int hi)
{
	return value < lo ? lo : (value > hi ? hi : value);
}

/* ============================================================================
 *   Map start
 * ========================================================================== */

public void Source2Mod_OnLevelInit(const char[] mapName, const char[] mapEntities, const char[] oldLevel, const char[] landmarkName, bool loadGame, bool background)
{
	ResetForMap();
}

// Everything is for one map. A vote of the last map that was still open goes
// with it, and so do its menu, nominations and rtv votes.
void ResetForMap()
{
	EndVoteMenu(false);
	g_VoteInProgress = false;
	g_NextMapDecided = false;
	g_RtvPassed = false;
	g_ChangeAtRoundEnd = false;
	g_Extends = 0;
	g_MapStartedAt = Source2ModEngine.GetEngineTime();

	g_Nominations.Clear();
	g_NominationOwners.Clear();
	for (int i = 0; i < MAX_PLAYERS; i++)
	{
		g_Players[i].rtv = false;
		g_Players[i].vote = NO_VOTE;
	}

	LoadMapList();
}

void LoadMapList()
{
	g_MapList.Clear();
	Source2ModMaps.ReadMapList(g_Settings.mapList, MAPLIST_FLAG_MAPSFOLDER, g_MapList);
	if (g_MapList.Length == 0)
		Source2ModApi.LogError("Map list \"%s\" is empty: no vote can be offered", g_Settings.mapList);
}

/* ============================================================================
 *   Players
 * ========================================================================== */

// A human with a controller. Bots never vote and are not counted.
bool IsVoter(int slot)
{
	CServerSideClient client = CServerSideClient(CPlayerSlot(slot));
	if (!client.IsValid || client.IsFakePlayer || !client.IsActive())
		return false;
	return CCSPlayerController.FromSlot(CPlayerSlot(slot)) != NULL_ENTITY;
}

int CountVoters()
{
	int count;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (IsVoter(i))
			count++;
	}
	return count;
}

// The slot's entry, re-opened when the slot changed hands: the engine keeps
// one client per slot for whoever takes it next, and a changelevel keeps the
// user id, so the id is what tells a new player from the old one.
int FindPlayer(int slot)
{
	if (slot < 0 || slot >= MAX_PLAYERS)
		return -1;
	CServerSideClient client = CServerSideClient(CPlayerSlot(slot));
	if (!client.IsValid)
		return -1;
	int userId = client.UserId;
	if (!g_Players[slot].occupied || g_Players[slot].userId != userId)
		g_Players[slot].Open(userId);
	return slot;
}

public Source2ModAction OnClientDisconnect(ClientDisconnectContext ctx, bool post)
{
	int slot = ctx.slot.Get();
	if (slot < 0 || slot >= MAX_PLAYERS || !g_Players[slot].occupied)
		return Action_Ignore;

	// The player's nomination stays with the map only while they are here.
	int index = g_NominationOwners.FindValue(g_Players[slot].userId);
	if (index != -1)
	{
		g_Nominations.Erase(index);
		g_NominationOwners.Erase(index);
	}

	g_Players[slot].occupied = false;
	g_Players[slot].rtv = false;
	g_Players[slot].vote = NO_VOTE;

	// One player fewer can be enough for rtv.
	if (!g_RtvPassed && g_Settings.rtvEnabled)
		CheckRtv();
	return Action_Ignore;
}

/* ============================================================================
 *   Chat
 * ========================================================================== */

// One line in a player's chat, behind the plugin's prefix (the "Prefix"
// phrase, in green). The leading space keeps the client from dropping the
// first colour code.
void ChatTo(int slot, const char[] text)
{
	CCSPlayerController player = CCSPlayerController.FromSlot(CPlayerSlot(slot));
	if (player == NULL_ENTITY || player.IsBot())
		return;
	char prefix[64], line[640];
	Source2ModTranslations.Translate("Prefix", CPlayerSlot(slot), prefix, sizeof(prefix));
	Source2ModApi.Format(line, sizeof(line), " %s%s%s %s", CHAT_GREEN, prefix, CHAT_DEFAULT, text);
	player.PrintToChat(line);
}

// Every player, each in their own language: "%t" in the format takes the
// player's text of the phrase that follows (SetFormatTarget).
void PrintToAll(const char[] format, any ...)
{
	char text[512];
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		Source2ModTranslations.SetFormatTarget(CPlayerSlot(i));
		Source2ModApi.Format(text, sizeof(text), format, ...);
		ChatTo(i, text);
	}
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
}

// One player, in their language.
void PrintTo(int slot, const char[] format, any ...)
{
	char text[512];
	Source2ModTranslations.SetFormatTarget(CPlayerSlot(slot));
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
	ChatTo(slot, text);
}

// The one who typed the command: in chat for a player, on the console for the
// server (and for a player's console command, the chat as well).
void Reply(Source2ModCommandContext ctx, const char[] format, any ...)
{
	char text[512];
	CPlayerSlot slot = ctx.GetPlayerSlot();
	Source2ModTranslations.SetFormatTarget(slot);
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);

	if (slot.Get() < 0 || CCSPlayerController.FromSlot(slot) == NULL_ENTITY)
		Source2ModCommands.ReplyToCommand(ctx, "%s", text);
	else
		ChatTo(slot.Get(), text);
}

/* ============================================================================
 *   When the end-of-map vote starts
 * ========================================================================== */

public void Timer_Check(any data)
{
	if (g_VoteInProgress || g_NextMapDecided || g_MapList.Length == 0)
		return;

	int secondsLeft;
	if (GetSecondsLeft(secondsLeft) && secondsLeft <= g_Settings.startSecondsLeft)
		StartVote(Vote_MapEnd);
}

// Seconds until mp_timelimit runs out; false when there is no time limit (or
// the match has not started: warmup, no game rules yet).
bool GetSecondsLeft(int &seconds)
{
	if (g_CvarTimelimit == null || g_CvarTimelimit.FloatValue <= 0.0)
		return false;
	CCSGameRules rules = Source2ModEntities.GetGameRules();
	if (rules == NULL_ENTITY || rules.m_bWarmupPeriod)
		return false;
	float elapsed = Source2ModApi.GetGlobalVars().curtime - rules.m_flGameStartTime;
	seconds = Source2ModMath.RoundFloatToInt(g_CvarTimelimit.FloatValue * 60.0 - elapsed);
	return true;
}

// Rounds until mp_maxrounds is reached; false when there is no round limit.
bool GetRoundsLeft(int &rounds)
{
	if (g_CvarMaxrounds == null || g_CvarMaxrounds.IntValue <= 0)
		return false;
	CCSGameRules rules = Source2ModEntities.GetGameRules();
	if (rules == NULL_ENTITY || rules.m_bWarmupPeriod)
		return false;
	rounds = g_CvarMaxrounds.IntValue - rules.m_totalRoundsPlayed;
	return true;
}

public Source2ModAction OnRoundEnd(IGameEvent event, bool post, bool &dontBroadcast)
{
	// Rock the vote passed with "round_end": the map goes now that the round
	// is over, a moment later so the round's end screen shows.
	if (g_ChangeAtRoundEnd)
	{
		g_ChangeAtRoundEnd = false;
		Source2ModScheduler.AddTimer(3.0, Timer_ChangeMap, 0, TIMER_FLAG_NO_MAPCHANGE);
		return Action_Ignore;
	}

	if (g_VoteInProgress || g_NextMapDecided || g_MapList.Length == 0)
		return Action_Ignore;

	// This round counts as played already here: the round limit is checked
	// against the ones still to come.
	int roundsLeft;
	if (GetRoundsLeft(roundsLeft) && roundsLeft - 1 <= g_Settings.startRoundsLeft)
		StartVote(Vote_MapEnd);
	return Action_Ignore;
}

/* ============================================================================
 *   The vote
 * ========================================================================== */

// Whether the map list's entry is the map running now, or one of the last
// ones. A list can name a map as the server does ("de_dust2") or by its
// Workshop id ("workshop/123"): FindMap brings both to the server's name.
bool IsSameMap(const char[] a, const char[] b)
{
	if (Source2ModUtils.Equal(a, b, false))
		return true;
	char found[PLATFORM_MAX_PATH];
	return Source2ModMaps.FindMap(a, found, sizeof(found)) != FindMap_NotFound && Source2ModUtils.Equal(found, b, false);
}

bool IsCurrentMap(const char[] map)
{
	char current[PLATFORM_MAX_PATH];
	Source2ModMaps.GetCurrentMap(current, sizeof(current));
	return IsSameMap(map, current);
}

bool IsRecentMap(const char[] map)
{
	char recent[PLATFORM_MAX_PATH], reason[8];
	int startTime;
	int count = Source2ModMaps.GetMapHistorySize();
	for (int i = 0; i < count && i < g_Settings.excludeRecent; i++)
	{
		if (Source2ModMaps.GetMapHistory(i, recent, sizeof(recent), reason, sizeof(reason), startTime) && IsSameMap(map, recent))
			return true;
	}
	return false;
}

bool CanExtend()
{
	int left;
	return g_Settings.extendEnabled && g_Extends < g_Settings.maxExtends && (GetSecondsLeft(left) || GetRoundsLeft(left));
}

// @return false when no vote could start (one runs already, nothing to offer)
bool StartVote(VoteReason reason)
{
	if (g_VoteInProgress)
		return false;

	// The nominations first, in the order they came, then maps of the list at
	// random -- never the map running now or one of the last ones.
	g_VoteMaps.Clear();
	char map[PLATFORM_MAX_PATH];
	for (int i = 0; i < g_Nominations.Length && g_VoteMaps.Length < g_Settings.voteMaps; i++)
	{
		g_Nominations.GetString(i, map, sizeof(map));
		g_VoteMaps.PushString(map);
	}

	ArrayList pool = new ArrayList(PLATFORM_MAX_PATH);
	for (int i = 0; i < g_MapList.Length; i++)
	{
		g_MapList.GetString(i, map, sizeof(map));
		if (!IsCurrentMap(map) && !IsRecentMap(map) && g_VoteMaps.FindString(map) == -1)
			pool.PushString(map);
	}
	while (g_VoteMaps.Length < g_Settings.voteMaps && pool.Length > 0)
	{
		int pick = Source2ModMath.RandomInt(0, pool.Length - 1);
		pool.GetString(pick, map, sizeof(map));
		g_VoteMaps.PushString(map);
		pool.Erase(pick);
	}
	delete pool;

	if (g_VoteMaps.Length == 0)
	{
		Source2ModApi.LogError("Nothing to vote on: the map list \"%s\" has no map but the current or recent ones", g_Settings.mapList);
		return false;
	}

	g_VoteReason = reason;
	g_VoteInProgress = true;
	for (int i = 0; i < MAX_PLAYERS; i++)
		g_Players[i].vote = NO_VOTE;

	// One menu for everyone, its texts in the server's language. Options can
	// only be picked, not rewritten per player; the chat lines are each
	// player's own.
	char text[PLATFORM_MAX_PATH], label[PLATFORM_MAX_PATH + 24];
	Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "Vote Title");
	bool extendOption = (reason != Vote_Rtv && CanExtend());

	if (HasHud() && g_Settings.hudVoteMenu)
	{
		g_VoteHudMenu = new CustomHudMenu(text);
		g_VoteHudMenu.Position = HudMenu_Left;
		g_VoteHudMenu.DimBackground = false;
		g_VoteHudMenu.CaptureInput = false;
		g_VoteHudMenu.CaptureWhenDead = true;
		for (int i = 0; i < g_VoteMaps.Length; i++)
		{
			g_VoteMaps.GetString(i, map, sizeof(map));
			bool nominated = g_Nominations.FindString(map) != -1;
			Source2ModApi.Format(label, sizeof(label), "%s\n%s", map, nominated ? "NOMINATED" : "MAP");
			g_VoteHudMenu.AddOption(label, HudMenu_Vote, i);
		}
		if (extendOption)
		{
			Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "Vote Extend");
			Source2ModApi.Format(label, sizeof(label), "%s\nEXTEND", text);
			g_VoteHudMenu.AddOption(label, HudMenu_Vote, VOTE_EXTEND);
		}
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		{
			if (IsVoter(i))
			{
				FindPlayer(i);
				g_VoteHudMenu.Open(CPlayerSlot(i));
			}
		}
		g_VoteSecondsLeft = g_Settings.voteDuration;
		UpdateVoteTimerAll();
		if (g_VoteTickRunning)
			Source2ModScheduler.KillTimer(g_VoteTickTimer);
		g_VoteTickTimer = Source2ModScheduler.AddTimer(1.0, Timer_VoteTick, 0, TIMER_FLAG_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
		g_VoteTickRunning = true;
	}
	else
	{
		g_VoteMenu = new CenterHtmlMenu(text);
		g_VoteMenu.ExitButton = true;
		g_VoteMenu.PostSelect = PostSelect_Close;
		g_VoteMenu.Timeout = g_Settings.voteDuration;
		for (int i = 0; i < g_VoteMaps.Length; i++)
		{
			g_VoteMaps.GetString(i, map, sizeof(map));
			g_VoteMenu.AddMenuOption(map, Menu_Vote, i);
		}
		if (extendOption)
		{
			Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "Vote Extend");
			g_VoteMenu.AddMenuOption(text, Menu_Vote, VOTE_EXTEND);
		}
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		{
			if (IsVoter(i))
			{
				FindPlayer(i);
				Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(i)), g_VoteMenu);
			}
		}
	}

	PrintToAll("%t", "Vote Started", g_Settings.voteDuration);
	g_VoteTimer = Source2ModScheduler.AddTimer(float(g_Settings.voteDuration), Timer_EndVote, 0, TIMER_FLAG_NO_MAPCHANGE);

	static const char reasons[][] = { "end of map", "rock the vote", "admin" };
	Source2ModApi.Log("Map vote started (%s): %d maps%s", reasons[reason], g_VoteMaps.Length, extendOption ? " and Extend" : "");
	return true;
}

void RecordVoteChoice(CCSPlayerController player, any data)
{
	int slot = FindPlayer(player.GetSlot());
	if (slot == -1)
		return;

	g_Players[slot].vote = data;

	char map[PLATFORM_MAX_PATH];
	if (data == VOTE_EXTEND)
		Source2ModTranslations.FormatPhrase(map, sizeof(map), CPlayerSlot(slot), "Vote Extend");
	else
		g_VoteMaps.GetString(data, map, sizeof(map));
	PrintTo(slot, "%t", "Voted For", map);
	if (HasHud())
	{
		if (g_Settings.hudToasts)
			CustomHud.ShowToast(CPlayerSlot(slot), HudToast_Success, "MAP VOTE", map, 3.0);
		UpdateVoteTimerAll();
	}

	// Everyone has voted: no reason to wait for the timer.
	int voters, voted;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (!IsVoter(i))
			continue;
		voters++;
		if (g_Players[i].occupied && g_Players[i].vote != NO_VOTE)
			voted++;
	}
	if (voted >= voters)
		Source2ModScheduler.NextFrame(Task_EndVoteNow);
}

public void HudMenu_Vote(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	if (!g_VoteInProgress || menu != g_VoteHudMenu)
		return;
	RecordVoteChoice(player, data);
}

public void Menu_Vote(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	if (!g_VoteInProgress || menu != g_VoteMenu)
		return;
	RecordVoteChoice(player, data);
}

public void Task_EndVoteNow(any data)
{
	if (!g_VoteInProgress)
		return;
	Source2ModScheduler.KillTimer(g_VoteTimer);
	FinishVote();
}

public void Timer_EndVote(any data)
{
	if (g_VoteInProgress)
		FinishVote();
}

void EndVoteMenu(bool clearHud = true)
{
	bool wasRunning = g_VoteTickRunning || g_VoteInProgress;
	if (g_VoteTickRunning)
	{
		Source2ModScheduler.KillTimer(g_VoteTickTimer);
		g_VoteTickRunning = false;
	}
	if (clearHud && wasRunning)
		HideVoteTimerAll();
	if (g_VoteHudMenu != null)
	{
		delete g_VoteHudMenu;
		g_VoteHudMenu = null;
	}
	if (g_VoteMenu == null)
		return;
	g_VoteMenu.Close();
	delete g_VoteMenu;
}

void FinishVote()
{
	g_VoteInProgress = false;
	EndVoteMenu();

	// The tally: maps 0..n-1, then Extend.
	int options = g_VoteMaps.Length;
	int[] counts = new int[options + 1];
	int total;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (!g_Players[i].occupied || g_Players[i].vote == NO_VOTE || !IsVoter(i))
			continue;
		int option = g_Players[i].vote == VOTE_EXTEND ? options : g_Players[i].vote;
		if (option >= 0 && option <= options)
		{
			counts[option]++;
			total++;
		}
	}

	// The most votes wins; a tie is drawn among the tied, and nobody voting is
	// a draw among the maps (never Extend).
	int best = -1;
	for (int i = 0; i <= options; i++)
	{
		if (counts[i] > 0 && (best == -1 || counts[i] > counts[best]))
			best = i;
	}
	int[] tied = new int[options + 1];
	int tiedCount;
	if (best == -1)
	{
		for (int i = 0; i < options; i++)
			tied[tiedCount++] = i;
	}
	else
	{
		for (int i = 0; i <= options; i++)
		{
			if (counts[i] == counts[best])
				tied[tiedCount++] = i;
		}
	}
	int winner = tied[Source2ModMath.RandomInt(0, tiedCount - 1)];

	if (winner == options)
	{
		ExtendMap();
		PrintToAll("%t", "Vote Extended", counts[winner], total);
		if (HasHud() && g_Settings.hudAnnouncements)
		{
			char sub[64];
			Source2ModApi.Format(sub, sizeof(sub), "%d / %d VOTES", counts[winner], total);
			for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
				if (IsVoter(i))
					CustomHud.ShowAnnounce(CPlayerSlot(i), "MAP EXTENDED", sub, 4.5, HudColor_Green);
		}
		Source2ModApi.Log("Map vote: extend (%d of %d votes)", counts[winner], total);
		return;
	}

	char map[PLATFORM_MAX_PATH];
	g_VoteMaps.GetString(winner, map, sizeof(map));
	if (!Source2ModMaps.SetNextMap(map))
	{
		Source2ModApi.LogError("The vote picked \"%s\", which the server does not find", map);
		return;
	}
	g_NextMapDecided = true;

	if (total == 0)
		PrintToAll("%t", "Vote No Votes", map);
	else
		PrintToAll("%t", "Vote Won", map, counts[winner], total);
	if (HasHud() && g_Settings.hudAnnouncements)
	{
		char sub[PLATFORM_MAX_PATH + 32];
		if (total > 0)
			Source2ModApi.Format(sub, sizeof(sub), "%s (%d/%d)", map, counts[winner], total);
		else
			Source2ModUtils.Copy(sub, sizeof(sub), map);
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
			if (IsVoter(i))
				CustomHud.ShowAnnounce(CPlayerSlot(i), "NEXT MAP", sub, 5.0, HudColor_Gold);
	}
	Source2ModApi.Log("Map vote: next map %s (%d of %d votes)", map, counts[winner], total);

	if (g_VoteReason == Vote_Rtv)
		ScheduleChange();
}

// Another stretch of the same map: mp_timelimit and mp_maxrounds grow by the
// configured amount (whichever limit the match has), and the end-of-map vote
// comes around again.
void ExtendMap()
{
	g_Extends++;
	if (g_CvarTimelimit != null && g_CvarTimelimit.FloatValue > 0.0)
		g_CvarTimelimit.SetFloat(g_CvarTimelimit.FloatValue + float(g_Settings.extendMinutes));
	if (g_CvarMaxrounds != null && g_CvarMaxrounds.IntValue > 0)
		g_CvarMaxrounds.SetInt(g_CvarMaxrounds.IntValue + g_Settings.extendRounds);
}

/* ============================================================================
 *   Map change after rock the vote
 * ========================================================================== */

void ScheduleChange()
{
	switch (g_Settings.rtvChangeTime)
	{
		case Change_Instant:
		{
			PrintToAll("%t", "Changing Soon");
			Source2ModScheduler.AddTimer(5.0, Timer_ChangeMap, 0, TIMER_FLAG_NO_MAPCHANGE);
		}
		case Change_RoundEnd:
		{
			g_ChangeAtRoundEnd = true;
			PrintToAll("%t", "Changing Round End");
		}
		// The match ends as it would; the game moves to the next map then.
		case Change_MapEnd:
			PrintToAll("%t", "Changing Map End");
	}
}

public void Timer_ChangeMap(any data)
{
	char map[PLATFORM_MAX_PATH];
	if (Source2ModMaps.GetNextMap(map, sizeof(map)))
		Source2ModMaps.ChangeLevel(map, "MapChooser: rock the vote");
}

/* ============================================================================
 *   rtv
 * ========================================================================== */

public void Cmd_Rtv(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int slot = ctx.GetPlayerSlot().Get();
	if (slot < 0 || !IsVoter(slot))
	{
		Reply(ctx, "%t", "Players Only");
		return;
	}
	if (!g_Settings.rtvEnabled)
	{
		Reply(ctx, "%t", "Rtv Disabled");
		return;
	}
	if (g_RtvPassed)
	{
		Reply(ctx, "%t", "Rtv Already Passed");
		return;
	}
	if (g_VoteInProgress)
	{
		Reply(ctx, "%t", "Vote In Progress");
		return;
	}
	float wait = float(g_Settings.rtvInitialDelay) - (Source2ModEngine.GetEngineTime() - g_MapStartedAt);
	if (wait > 0.0)
	{
		Reply(ctx, "%t", "Rtv Not Yet", Source2ModMath.Ceil2Int(wait));
		return;
	}
	int voters = CountVoters();
	if (voters < g_Settings.rtvMinPlayers)
	{
		Reply(ctx, "%t", "Rtv Min Players", g_Settings.rtvMinPlayers);
		return;
	}

	FindPlayer(slot);
	if (g_Players[slot].rtv)
	{
		Reply(ctx, "%t", "Rtv Already Voted", CountRtv(), RtvNeeded(voters));
		return;
	}
	g_Players[slot].rtv = true;

	char name[128];
	CCSPlayerController.FromSlot(CPlayerSlot(slot)).GetPlayerName(name, sizeof(name));
	int rtvCount = CountRtv();
	int rtvNeed = RtvNeeded(voters);
	PrintToAll("%t", "Rtv Requested", name, rtvCount, rtvNeed);
	if (HasHud() && g_Settings.hudToasts)
	{
		char toast[192];
		Source2ModApi.Format(toast, sizeof(toast), "%s (%d / %d)", name, rtvCount, rtvNeed);
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
			if (IsVoter(i))
				CustomHud.ShowToast(CPlayerSlot(i), HudToast_Info, "ROCK THE VOTE", toast, 3.5);
	}
	CheckRtv();
}

int CountRtv()
{
	int count;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (g_Players[i].occupied && g_Players[i].rtv && IsVoter(i))
			count++;
	}
	return count;
}

int RtvNeeded(int voters)
{
	int needed = Source2ModMath.Ceil2Int(float(voters) * g_Settings.rtvRatio);
	return needed < 1 ? 1 : needed;
}

void CheckRtv()
{
	int voters = CountVoters();
	if (voters == 0 || voters < g_Settings.rtvMinPlayers || CountRtv() < RtvNeeded(voters))
		return;

	g_RtvPassed = true;
	PrintToAll("%t", "Rtv Passed");

	// A map already picked (the end-of-map vote ran, an admin set it) is
	// simply changed to; otherwise the vote decides it first.
	if (g_NextMapDecided)
		ScheduleChange();
	else
		StartVote(Vote_Rtv);
}

/* ============================================================================
 *   nominate
 * ========================================================================== */

public void Cmd_Nominate(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int slot = ctx.GetPlayerSlot().Get();
	if (slot < 0 || !IsVoter(slot))
	{
		Reply(ctx, "%t", "Players Only");
		return;
	}
	if (!g_Settings.nominationsEnabled)
	{
		Reply(ctx, "%t", "Nominations Disabled");
		return;
	}
	if (g_VoteInProgress || g_NextMapDecided)
	{
		Reply(ctx, "%t", "Nominations Closed");
		return;
	}

	if (args.ArgC() < 2)
	{
		OpenNominateMenu(slot);
		return;
	}

	// A typed name: an entry of the list it is, or the one it is part of when
	// that is only one ("dust" -> "de_dust2").
	char typed[PLATFORM_MAX_PATH], map[PLATFORM_MAX_PATH], match[PLATFORM_MAX_PATH];
	args.Arg(1, typed, sizeof(typed));
	int matches;
	for (int i = 0; i < g_MapList.Length; i++)
	{
		g_MapList.GetString(i, map, sizeof(map));
		if (Source2ModUtils.Equal(map, typed, false))
		{
			strcopyMap(match, map);
			matches = 1;
			break;
		}
		if (Source2ModUtils.Find(map, typed, false) != -1)
		{
			if (matches++ == 0)
				strcopyMap(match, map);
		}
	}
	if (matches == 0)
	{
		Reply(ctx, "%t", "Map Not In List", typed);
		return;
	}
	if (matches > 1)
	{
		Reply(ctx, "%t", "Map Ambiguous", typed);
		return;
	}
	Nominate(slot, match);
}

void strcopyMap(char[] dest, const char[] source)
{
	Source2ModUtils.Copy(dest, PLATFORM_MAX_PATH, source);
}

void OpenNominateMenu(int slot)
{
	char text[PLATFORM_MAX_PATH], map[PLATFORM_MAX_PATH], label[PLATFORM_MAX_PATH + 24];
	Source2ModTranslations.FormatPhrase(text, sizeof(text), CPlayerSlot(slot), "Nominate Title");
	if (HasHud() && g_Settings.hudNominateMenu)
	{
		CloseNomHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu(text);
		menu.Position = HudMenu_Left;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;
		for (int i = 0; i < g_MapList.Length; i++)
		{
			g_MapList.GetString(i, map, sizeof(map));
			bool current = IsCurrentMap(map);
			bool recent = !current && IsRecentMap(map);
			bool nominated = !current && !recent && g_Nominations.FindString(map) != -1;
			bool unavailable = current || recent || nominated;
			Source2ModApi.Format(label, sizeof(label), "%s\n%s", map, current ? "CURRENT" : (recent ? "RECENT" : (nominated ? "NOMINATED" : "NOMINATE")));
			menu.AddOption(label, HudMenu_Nominate, i, unavailable);
		}
		g_NomHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}
	CenterHtmlMenu menu = new CenterHtmlMenu(text);
	menu.PostSelect = PostSelect_Close;
	for (int i = 0; i < g_MapList.Length; i++)
	{
		g_MapList.GetString(i, map, sizeof(map));
		bool unavailable = IsCurrentMap(map) || IsRecentMap(map) || g_Nominations.FindString(map) != -1;
		menu.AddMenuOption(map, Menu_Nominate, i, unavailable);
	}
	menu.OnEnd(Menu_NominateEnd);
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void HudMenu_Nominate(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	CloseNomHudMenu(slot);
	char map[PLATFORM_MAX_PATH];
	if (data < 0 || data >= g_MapList.Length)
		return;
	g_MapList.GetString(data, map, sizeof(map));
	Nominate(slot, map);
}

public void Menu_Nominate(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	char map[PLATFORM_MAX_PATH];
	if (data < 0 || data >= g_MapList.Length)
		return;
	g_MapList.GetString(data, map, sizeof(map));
	Nominate(player.GetSlot(), map);
}

// The menu is this player's own: it goes once they are done with it.
public void Menu_NominateEnd(CCSPlayerController player, CenterHtmlMenu menu, CenterHtmlMenuEnd reason)
{
	delete menu;
}

// From the command or the menu: the answer goes to the player's chat.
void Nominate(int slot, const char[] map)
{
	if (FindPlayer(slot) == -1)
		return;
	if (g_VoteInProgress || g_NextMapDecided)
	{
		PrintTo(slot, "%t", "Nominations Closed");
		return;
	}
	if (IsCurrentMap(map))
	{
		PrintTo(slot, "%t", "Map Is Current", map);
		return;
	}
	if (IsRecentMap(map))
	{
		PrintTo(slot, "%t", "Map Is Recent", map);
		return;
	}

	int userId = g_Players[slot].userId;
	int existing = g_Nominations.FindString(map);
	if (existing != -1)
	{
		PrintTo(slot, "%t", g_NominationOwners.Get(existing) == userId ? "Map Already Yours" : "Map Already Nominated", map);
		return;
	}

	// One nomination a player: a new one replaces theirs. The vote has room
	// for so many; a full list takes no new player's map.
	int own = g_NominationOwners.FindValue(userId);
	if (own == -1 && g_Nominations.Length >= g_Settings.voteMaps)
	{
		PrintTo(slot, "%t", "Nominations Full");
		return;
	}
	if (own != -1)
	{
		g_Nominations.Erase(own);
		g_NominationOwners.Erase(own);
	}
	g_Nominations.PushString(map);
	g_NominationOwners.Push(userId);

	char name[128];
	CCSPlayerController.FromSlot(CPlayerSlot(slot)).GetPlayerName(name, sizeof(name));
	PrintToAll("%t", own != -1 ? "Nomination Changed" : "Nominated", name, map);
}

/* ============================================================================
 *   nextmap, timeleft
 * ========================================================================== */

public void Cmd_Nextmap(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	char map[PLATFORM_MAX_PATH];
	if (g_NextMapDecided && Source2ModMaps.GetNextMap(map, sizeof(map)))
		Reply(ctx, "%t", "Next Map", map);
	else
		Reply(ctx, "%t", "Next Map Pending");
}

public void Cmd_Timeleft(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int seconds, rounds;
	bool hasTime = GetSecondsLeft(seconds), hasRounds = GetRoundsLeft(rounds);
	if (hasTime)
	{
		if (seconds < 0)
			seconds = 0;
		Reply(ctx, "%t", "Time Left", seconds / 60, seconds % 60);
	}
	if (hasRounds)
		Reply(ctx, "%t", "Rounds Left", rounds < 0 ? 0 : rounds);
	if (!hasTime && !hasRounds)
		Reply(ctx, "%t", "No Time Limit");
}

/* ============================================================================
 *   Admin
 * ========================================================================== */

public void Cmd_Mapvote(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (g_VoteInProgress)
	{
		Reply(ctx, "%t", "Vote In Progress");
		return;
	}
	// A new vote replaces what was picked.
	g_NextMapDecided = false;
	if (StartVote(Vote_Admin))
		Reply(ctx, "%t", "Vote Started", g_Settings.voteDuration);
}

public void Cmd_Setnextmap(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (args.ArgC() < 2)
	{
		Reply(ctx, "%t", "Setnextmap Usage");
		return;
	}
	char typed[PLATFORM_MAX_PATH], found[PLATFORM_MAX_PATH];
	args.Arg(1, typed, sizeof(typed));
	if (Source2ModMaps.FindMap(typed, found, sizeof(found)) == FindMap_NotFound || !Source2ModMaps.SetNextMap(typed))
	{
		Reply(ctx, "%t", "Map Not Found", typed);
		return;
	}
	g_NextMapDecided = true;
	PrintToAll("%t", "Next Map Set", typed);
}
