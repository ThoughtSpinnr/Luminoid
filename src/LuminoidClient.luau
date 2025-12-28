--!strict
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local TableUtil = require(Packages.TableUtil)
local Timer = require(Packages.Timer)
local Trove = require(Packages.Trove)

local Simulation = require(script.Parent.Simulation)

local REMOTES_FOLDER = script.Parent:WaitForChild("Instances")

--[=[
	@class LuminoidClient
	@client

	The component of Luminoid that runs on the client. State updates are received from the LuminoidServer instance with the
	same identifier as the LuminoidClient instance and applied to the simulation running locally.
	
	If the commanding player for the server instance of this Luminoid is the local player, then commands will be generated
	and processed onto the simulation locally. These commands will then be sent to the server instance to be processed onto
	its simulation. When a new state is received from the server in this case, locally processed commands that have yet to be
	processed by the server are re-processed onto the local simulation. This is referred to as rollback and resimulation, or
	reconciliation.
]=]
local LuminoidClient = {}
LuminoidClient.__index = LuminoidClient

-- stylua: ignore
export type Class = typeof(setmetatable({} :: {
	ID: string
}, LuminoidClient))

type ClassInternal = Class & typeof(setmetatable(
	{} :: {
		trove: Trove.Trove,
		startTime: number,
		simulation: Simulation.LuminoidSimulation<any, any>,
		commanderId: number,
		lastServerSerial: number,
		predictedCommands: { Simulation.SimulationCommand<any> },
		net: {
			folder: Folder,
			state: UnreliableRemoteEvent,
			command: UnreliableRemoteEvent,
		},
		heartbeatConnection: RBXScriptConnection?,
		debugSkipResim: boolean,
	},
	LuminoidClient
	))

--[=[
	Constructs a new instance of the Luminoid client component with the given id. This instance will automatically bind itself
	to the LuminoidServer instance with the same id.

	@param id string -- The identifier belonging to this Luminoid
	@return LuminoidClient -- The instance of this Luminoid client component
]=]
function LuminoidClient.new<T, C>(id: string): Class
	assert(RunService:IsClient(), "LuminoidClient can only be created on the client")
	
	local trove = Trove.new()

	local instanceFolder = REMOTES_FOLDER:WaitForChild(id) :: Folder

	local netStateReplication = instanceFolder:WaitForChild("StateReplication") :: UnreliableRemoteEvent
	local netSendCommand = instanceFolder:WaitForChild("SendCommand") :: UnreliableRemoteEvent
	local simulationModule = ((instanceFolder:WaitForChild("__simRef") :: ObjectValue).Value :: ModuleScript?)
	assert(simulationModule, `The server instance of Luminoid "{id}" is using a simulation that is inaccessible to the client`)
	
	local simClass = require(simulationModule)
	local sim = simClass.new()

	local self: ClassInternal = setmetatable({
		ID = id,
		trove = trove,
		startTime = tick(),
		simulation = sim,
		commanderId = instanceFolder:GetAttribute("CommanderId") :: number,
		lastServerSerial = 0,
		predictedCommands = {},
		net = {
			folder = instanceFolder,
			state = netStateReplication,
			command = netSendCommand,
		},
		debugSkipResim = false,
	}, LuminoidClient)

	instanceFolder:GetAttributeChangedSignal("CommanderId"):Connect(function()
		self.commanderId = instanceFolder:GetAttribute("CommanderId") :: number
		if self.commanderId ~= Players.LocalPlayer.UserId then
			self.predictedCommands = {}
		end
	end)

	instanceFolder.Destroying:Connect(function()
		self:Destroy()
	end)

	netStateReplication.OnClientEvent:Connect(function(serverTime: number, serverSimSerial: number, simulationState: Simulation.SimulationState<T>)
		if self.lastServerSerial > serverSimSerial then
			return
		end

		self.lastServerSerial = serverSimSerial

		if self.commanderId == Players.LocalPlayer.UserId then
			local unconfirmedCommands = {}
			
			if self.debugSkipResim then
				return
			end

			for _, command in ipairs(self.predictedCommands) do
				if command.Serial > serverSimSerial then
					table.insert(unconfirmedCommands, command)
				end
			end

			for _, command in ipairs(unconfirmedCommands) do
				simulationState = sim:Step(simulationState, command)
			end

			self.predictedCommands = unconfirmedCommands
			return
		end

		sim:SetState(serverSimSerial, simulationState)
	end)

	UserInputService.InputBegan:Connect(function(input: InputObject, gameProcessedEvent: boolean)
		if not gameProcessedEvent and input.KeyCode == Enum.KeyCode.RightShift then
			self.debugSkipResim = not self.debugSkipResim
		end
	end)

	sim:Init(sim:GetState(), trove:Extend())

	return self :: Class
end

function LuminoidClient.__getUptime(self: ClassInternal): number
	return tick() - self.startTime
end

function LuminoidClient.__queueCommand(self: ClassInternal)
	local command = self.simulation:GenerateCommand()
	
	-- DEBUG
	if UserInputService:IsKeyDown(Enum.KeyCode.BackSlash) then
		return
	elseif UserInputService:IsKeyDown(Enum.KeyCode.LeftBracket) then
		command.DeltaTime *= 0.5
	elseif UserInputService:IsKeyDown(Enum.KeyCode.RightBracket) then
		command.DeltaTime *= 2
	end
	
	table.insert(self.predictedCommands, command)
	self.net.command:FireServer(command)
	self.simulation:Step(self.simulation:GetState(), command)
end

--[=[
	@within LuminoidClient
	@method GetSimulationState
	
	Retrieves the current state of this Luminoid's simulation.

	@return SimulationState -- The current state
]=]
function LuminoidClient.GetSimulationState(self: ClassInternal)
	return table.clone(self.simulation:GetState())
end

--[=[
	@within LuminoidClient
	@method Start
	
	Starts the generating of simulation commands. These commands are processed onto the local simulation and sent to the server
	for processing there.

	:::info Only necessary if commanding
	This method must only be called if the Luminoid's commander is the local player. Otherwise, calling this method will do nothing.
	:::
]=]
function LuminoidClient.Start(self: ClassInternal)
	if self.heartbeatConnection then
		return
	end
	self.trove:Add(RunService.Heartbeat:Connect(function(dt: number)
		if self.commanderId == Players.LocalPlayer.UserId then
			self:__queueCommand()
		end
	end))
end

--[=[
	@within LuminoidClient
	@method Stop
	
	Stops the generating of simulation commands.
]=]
function LuminoidClient.Stop(self: ClassInternal)
	if self.heartbeatConnection then
		self.heartbeatConnection:Disconnect()
	end
end

--[=[
	@within LuminoidClient
	@method Destroy
	
	Destroys this LuminoidClient instance and cleans up any instances created by its simulation.
]=]
function LuminoidClient.Destroy(self: ClassInternal)
	self.trove:Destroy()
end

return {
	new = LuminoidClient.new,
}
