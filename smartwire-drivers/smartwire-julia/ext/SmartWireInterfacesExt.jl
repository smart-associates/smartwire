# (#986) Package extension: DBInterface.jl and Tables.jl methods for
# SmartWire, loaded when the session has SmartWire, DBInterface and Tables.
# The methods are in src/interfaces.jl, which include mode loads too
# (src/SmartWireInterfaces.jl).
module SmartWireInterfacesExt
import SmartWire, DBInterface, Tables
include(joinpath(@__DIR__, "..", "src", "interfaces.jl"))
end
