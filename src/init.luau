local RunService = game:GetService("RunService")

local Simulation = require(script.Simulation)

export type SimulationCommand<T> = Simulation.SimulationCommand<T>
export type SimulationState<T> = Simulation.SimulationState<T>
export type LuminoidSimulation<T, C> = Simulation.LuminoidSimulation<T, C>
export type LuminoidSimulationClass<T, C> = Simulation.LuminoidSimulationClass<T, C>

return {
	LuminoidServer = require(script.LuminoidServer),
	LuminoidClient = require(script.LuminoidClient),
	Simulation = Simulation,
}
