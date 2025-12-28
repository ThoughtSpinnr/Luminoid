local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Packages = ReplicatedStorage.Packages

local Trove = require(Packages.Trove)

local DEFAULT_STATE = {
	CFrame = CFrame.identity,
}

local DEFAULT_COMMAND = {
	DeltaTime = 0,
	Serial = 0,
	Payload = {},
}

export type SimulationCommand<T> = {
	DeltaTime: number,
	Serial: number,
	Payload: T,
}

export type SimulationState<T> = {
	CFrame: CFrame,
} & T

export type LuminoidSimulation<T, C> = {
	__stepNumber: number,
	SetState: (self: LuminoidSimulation<T, C>, stepNumber: number, simulationState: SimulationState<T>) -> (),
	GetState: (self: LuminoidSimulation<T, C>) -> SimulationState<T>,
	GenerateCommand: (self: LuminoidSimulation<T, C>) -> SimulationCommand<C>,
	Init: (self: LuminoidSimulation<T, C>, initialState: SimulationState<T>, trove: any) -> (),
	Step: (self: LuminoidSimulation<T, C>, currentState: SimulationState<T>, command: SimulationCommand<C>) -> SimulationState<T>,
}

export type LuminoidSimulationClass<T, C> = {
	__defaultCommand: C,
	new: <T>() -> LuminoidSimulation<T, C>,
}

type LuminoidBaseSimulationClass = {
	extend: <T, C>(self: LuminoidSimulationClass<typeof(DEFAULT_STATE), C>, name: string, defaultState: T, defaultCommand: C) -> LuminoidSimulationClass<T, C>,
} & LuminoidSimulationClass<typeof(DEFAULT_STATE), typeof(DEFAULT_COMMAND)>

local function handleNewMethod(self, key, value)
	if key == "Step" or key == "GenerateCommand" then
		assert(typeof(value) == "function", `Attempt to assign invalid value to Simulation:{key}()`)

		if key == "Step" then
			local trove = Trove.new()
			self:Init(self.__defaultState, trove)
			local nextState = value(self, table.clone(self.__defaultState), 0, self.__defaultCommand)
			trove:Destroy()
			assert(typeof(nextState) == "table", "Simulation:Step() must return the next state of the Simulation")
			assert(typeof(nextState.CFrame) == "CFrame", 'Simulation:Step() must return a table with member "CFrame" of type CFrame')
			rawset(self, key, function<T, C>(self, currentState: SimulationState<T>, command: SimulationCommand<C>)
				self:SetState(command.Serial, value(self, currentState, command.DeltaTime, command.Payload))
				return self.__simulationState
			end)
		elseif key == "GenerateCommand" then
			local lastCommand = tick()
			rawset(self, key, function(self)
				self.__stepNumber += 1
				local now = tick()
				local command = {
					DeltaTime = now - lastCommand,
					Serial = self.__stepNumber,
					Payload = value(self),
				}
				lastCommand = now
				return command
			end)
		end
		return
	end
	rawset(self, key, value)
end

local simulationClassPrototype = {
	isLuminoidSimulation = true,
	__simulationName = "Simulation",
	__defaultState = DEFAULT_STATE,
	__defaultCommand = {},
	Init = function(self: any) end,
	Step = function(self: any)
		warn(`{self.__simulationName} has no Step() method defined`)
		return DEFAULT_STATE
	end,
	GenerateCommand = function(self: any)
		warn(`{self.__simulationName} has no GenerateCommand() method defined`)
		return DEFAULT_COMMAND
	end,
}

local simulationClassMetatable = {
	__newindex = handleNewMethod,
	__index = simulationClassPrototype,
	__tostring = function(self)
		return self.__simulationName
	end,
}

local simulationInstancePrototype = {
	__tostring = function(self)
		return `SimulationInstance[{self.__simulationName}]`
	end,
	__simulationState = DEFAULT_STATE,
	__stepNumber = 0,
	SetState = function(self: any, stepNumber: number, simulationState: any)
		self.__stepNumber = stepNumber
		self.__simulationState = simulationState
		if self.PostStep and typeof(self.PostStep) == "function" then
			self:PostStep(self.__simulationState)
		end
	end,
	GetState = function(self: any)
		return table.clone(self.__simulationState)
	end,
}

local Simulation = (setmetatable({}, simulationClassMetatable) :: any) :: LuminoidBaseSimulationClass
Simulation.__index = Simulation

local mt = setmetatable(table.clone(simulationInstancePrototype), Simulation)
mt.__index = mt

function Simulation.new()
	return setmetatable({}, mt)
end

function Simulation:extend<T, C>(name: string, defaultState: SimulationState<T>, defaultCommand: C): LuminoidSimulationClass<T, C>
	if typeof(defaultState) ~= "table" then
		error("Simulation default state must be a table")
	end

	if typeof(defaultState.CFrame) ~= "CFrame" then
		error('Simulation default state requires member "CFrame" of type CFrame')
	end

	if typeof(defaultCommand) ~= "table" then
		error("Simulation default command must be a table")
	end

	local class = setmetatable({
		__simulationName = name,
		__defaultState = defaultState,
		__defaultCommand = defaultCommand,
	}, getmetatable(self :: any))
	class.__index = class

	local mt = setmetatable(table.clone(simulationInstancePrototype), class)
	mt.__index = mt

	function class.new()
		local self = setmetatable({
			__simulationState = defaultState,
			__stepNumber = 0,
		}, mt)

		return (self :: any) :: LuminoidSimulation<T, C>
	end

	return (class :: any) :: LuminoidSimulationClass<T, C>
end

return Simulation
