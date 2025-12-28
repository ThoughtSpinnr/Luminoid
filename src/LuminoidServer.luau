--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Packages = ReplicatedStorage.Packages

local TableUtil = require(Packages.TableUtil)
local Timer = require(Packages.Timer)
local Trove = require(Packages.Trove)

local Simulation = require(script.Parent.Simulation)

local REMOTES_FOLDER
if RunService:IsServer() then
	REMOTES_FOLDER = Instance.new("Folder")
	REMOTES_FOLDER.Name = "Instances"
	REMOTES_FOLDER.Parent = script.Parent
end

--[=[
	@class LuminoidServer
	@server

	The component of Luminoid that runs on the server. Commands are received from the Luminoid's commander and processed onto
	the simulation, stepping it forward, at the framerate defined in the Luminoid's config. The new simulation state is then
	unreliably replicated to each player the Luminoid is set to replicate to.
]=]
local LuminoidServer = {}
LuminoidServer.__index = LuminoidServer

--[=[
	@interface LuminoidConfig
	@within LuminoidServer
	@field FpsHz number
	@field MaxCommandFpsHz number?

	The configuration provided to a LuminoidServer instance.

	`FpsHz` is the frequency at which the Luminoid will process queued commands and step the simulation forward.

	`MaxCommandFpsHz` is the maximum frequency at which clients are allowed to step their simulation forward. Incoming commands
	with a `DeltaTime` lower than `1 / MaxCommandFpsHz` will have their `DeltaTime` bumped up to this minimum value. This is
	useful in case there are any computations within the simulation that might fail when `DeltaTime` is too small.
]=]
export type LuminoidConfig = {
	FpsHz: number,
	MaxCommandFpsHz: number,
}

-- stylua: ignore
export type Class = typeof(setmetatable({} :: {
	ID: string,
}, LuminoidServer))

type ClassInternal = Class & typeof(setmetatable(
	{} :: {
		trove: Trove.Trove,
		config: LuminoidConfig,
		startTime: number,
		lastStep: number,
		elapsedTimeClient: number,
		stepTimer: typeof(Timer.new(0)),
		simulation: Simulation.LuminoidSimulation<any, any>,
		confirmedCommandPayload: any,
		confirmedCommandSerial: number,
		commandQueue: { Simulation.SimulationCommand<any> },
		commander: Player?,
		stateListeners: { Player },
		net: {
			folder: Folder,
			state: UnreliableRemoteEvent,
			command: UnreliableRemoteEvent,
		},
	},
	LuminoidServer
	))

--[=[
	Constructs a new instance of the Luminoid server component with the given id, simulation, and configs.

	@param id string -- The identifier belonging to this Luminoid
	@param simulationModule ModuleScript -- A ModuleScript that returns the simulation that this Luminoid will use
	@param config LuminoidConfig -- The configuration for this Luminoid instance
	@return LuminoidServer -- The instance of this Luminoid server component
]=]
function LuminoidServer.new<T, C>(id: string, simulationModule: ModuleScript, config: LuminoidConfig): Class
	assert(RunService:IsServer(), "LuminoidServer can only be created on the server")
	assert(typeof(id) == "string", "LuminoidServer identifier must be a string")
	assert(typeof(simulationModule) == "Instance" and simulationModule:IsA("ModuleScript"), "The simulation provided to Luminoid must be a ModuleScript")
	assert(typeof(config.FpsHz) == "number", "Luminoid framerate must be a number")

	local trove = Trove.new()
	local stepTimer = trove:Add(Timer.new(1 / config.FpsHz))

	local simClass = require(simulationModule)
	local sim = simClass.new()

	local now = tick()

	local instanceFolder = trove:Add(Instance.new("Folder"))
	instanceFolder.Name = id

	local netStateReplication = Instance.new("UnreliableRemoteEvent")
	netStateReplication.Name = "StateReplication"
	netStateReplication.Parent = instanceFolder

	local netSendCommand = Instance.new("UnreliableRemoteEvent")
	netSendCommand.Name = "SendCommand"
	netSendCommand.Parent = instanceFolder

	local simulationRef = Instance.new("ObjectValue")
	simulationRef.Name = "__simRef"
	simulationRef.Value = simulationModule
	simulationRef.Parent = instanceFolder

	local self: ClassInternal = setmetatable({
		ID = id,
		trove = trove,
		config = config,
		startTime = now,
		lastStep = 0,
		elapsedTimeClient = 0,
		stepTimer = stepTimer,
		simulation = sim,
		confirmedCommandPayload = simulationModule.__defaultCommand,
		confirmedCommandSerial = 0,
		commandQueue = {},
		commander = nil,
		stateListeners = {},
		net = {
			folder = instanceFolder,
			state = netStateReplication,
			command = netSendCommand,
		},
	}, LuminoidServer)

	stepTimer.Tick:Connect(function(...: any)
		self:__processCommands()
	end)

	netSendCommand.OnServerEvent:Connect(function(player: Player, command: Simulation.SimulationCommand<any>)
		if player ~= self.commander then
			return
		end
		self:__onCommandReceived(command)
	end)

	instanceFolder.Parent = REMOTES_FOLDER
	sim:Init(sim:GetState(), trove:Extend())

	return self :: Class
end

function LuminoidServer.__getUptime(self: ClassInternal): number
	return tick() - self.startTime
end

function LuminoidServer.__onCommandReceived(self: ClassInternal, command: Simulation.SimulationCommand<any>)
	if typeof(command.DeltaTime) ~= "number" or command.Serial <= self.confirmedCommandSerial or typeof(command.Payload) ~= "table" or command.DeltaTime <= 0 then
		return
	end

	for k, v in command.Payload do
		if typeof(self.simulation.__defaultCommand[k]) ~= typeof(v) then
			return
		end
	end

	-- Surprisingly, this doesn't cause many mispredicts. Here's an example to explain why: A user sending commands @ 240hz
	-- with a `MaxCommandFpsHz` of 120 will have all of their command DeltaTimes doubled, but half of their commands each
	-- step will be dropped because those commands would now put them too far ahead. The only way they would mispredict is
	-- if their command inputs changed every (clientFps / maxServerFps) = 2, so every 2nd frame, because the commands with
	-- differing inputs would be dropped by the server. Additionally, as long as `MaxCommandFpsHz` is large enough, anyone
	-- who legitimately exceeds it due to high framerate will have such small frame times that it will be hardly noticeable
	-- if the commands for those frames are dropped, since their movement per-frame is so miniscule.
	if self.config.MaxCommandFpsHz and command.DeltaTime < 1 / self.config.MaxCommandFpsHz then
		command.DeltaTime = 1 / self.config.MaxCommandFpsHz
	end

	table.insert(self.commandQueue, command)
end

function LuminoidServer.__processCommands(self: ClassInternal)
	local uptime = self:__getUptime()
	local dt = uptime - self.lastStep
	self.lastStep = uptime

	if dt > 0.5 then
		return
	end

	table.sort(self.commandQueue, function(a, b)
		return a.Serial < b.Serial
	end)

	for i, command in ipairs(self.commandQueue) do
		-- If client is too far ahead, drop the remaining commands queued for this frame
		if self.elapsedTimeClient - uptime > 100 / 1000 or command.DeltaTime > 150 / 1000 then
			break
		end
		self.elapsedTimeClient += command.DeltaTime
		self.simulation:Step(self.simulation:GetState(), command)
		if i == #self.commandQueue then
			self.confirmedCommandPayload = command.Payload
		end
	end

	self.confirmedCommandSerial = self.simulation.__stepNumber
	self.commandQueue = {}

	-- If client is too far behind, re-dispatch the last processed command but with a longer DeltaTime
	if uptime - self.elapsedTimeClient > 80 / 1000 then
		self.elapsedTimeClient += dt
		self.simulation:Step(self.simulation:GetState(), {
			DeltaTime = dt,
			Serial = self.confirmedCommandSerial,
			Payload = self.confirmedCommandPayload,
		})
	end

	local newState = self.simulation:GetState()

	for _, listener in self.stateListeners do
		self.net.state:FireClient(listener, uptime, self.confirmedCommandSerial, newState)
	end
end

--[=[
	@within LuminoidServer
	@method Start

	Starts the processing of commands onto this Luminoid's simulation.
]=]
function LuminoidServer.Start(self: ClassInternal)
	self.startTime = tick()
	self.lastStep = 0
	self.elapsedTimeClient = 0
	self.stepTimer:Start()
end

--[=[
	@within LuminoidServer
	@method Stop

	Stops the processing of commands onto this Luminoid's simulation.
]=]
function LuminoidServer.Stop(self: ClassInternal)
	self.stepTimer:Stop()
end

--[=[
	@within LuminoidServer
	@method Teleport

	Force updates the internal position of the Luminoid simulation to the position specified.

	@param position Vector3 -- The position to teleport to
]=]
function LuminoidServer.Teleport(self: ClassInternal, position: Vector3)
	local state = self:GetSimulationState()
	state.CFrame = state.CFrame.Rotation + position
	self.simulation:SetState(self.confirmedCommandSerial, state)
end

--[=[
	@within LuminoidServer
	@method GetSimulationState
	
	Retrieves the current state of this Luminoid's simulation.

	@return SimulationState -- The current state
]=]
function LuminoidServer.GetSimulationState(self: ClassInternal)
	return self.simulation:GetState()
end

--[=[
	@within LuminoidServer
	@method SetCommander

	Assigns command over this Luminoid to the specified player. This player will be allowed to queue commands to be processed by
	this Luminoid's simulation on each step.

	@param player Player -- The player who will have command over this Luminoid
]=]
function LuminoidServer.SetCommander(self: ClassInternal, player: Player)
	self.commander = player
	self.net.folder:SetAttribute("CommanderId", player.UserId)
end

--[=[
	@within LuminoidServer
	@method StartReplicatingTo

	Starts replication of this Luminoid's state to the given list of players. These players will be able to listen to state changes
	for this Luminoid by creating an instance of LuminoidClient with the same identifier as this Luminoid. Selectively replicating
	to specific players is useful for implementing fog of war or different loading zones where certain players should not be visible.

	@param players { Player } -- The players to begin replication to
]=]
function LuminoidServer.StartReplicatingTo(self: ClassInternal, players: { Player })
	for _, listener in players do
		if not table.find(self.stateListeners, listener) then
			table.insert(self.stateListeners, listener)
		end
	end
end

--[=[
	@within LuminoidServer
	@method StopReplicatingTo

	Stops replication of this Luminoid's state to the given list of players. These players will no longer receive state changes for
	this Luminoid.

	@param players { Player } -- The players to stop replication to
]=]
function LuminoidServer.StopReplicatingTo(self: ClassInternal, players: { Player })
	for _, listener in players do
		local i = table.find(self.stateListeners, listener)
		if i then
			TableUtil.SwapRemove(self.stateListeners, i)
		end
	end
end

--[=[
	@within LuminoidServer
	@method Destroy

	Destroys this LuminoidServer instance and cleans up any instances created by its simulation.
]=]
function LuminoidServer.Destroy(self: ClassInternal)
	self.trove:Destroy()
end

return {
	new = LuminoidServer.new,
}
