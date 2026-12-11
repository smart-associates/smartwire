# (#986) DBInterface.jl and Tables.jl for SmartWire in include mode. Load the
# two packages, then the driver, then this file:
#
#     using DBInterface, Tables
#     include("/path/to/smartwire-julia/src/SmartWire.jl"); using .SmartWire
#     include("/path/to/smartwire-julia/src/SmartWireInterfaces.jl")
#
# Include this file in the module that holds SmartWire (Main by default).
# In package mode (Pkg.develop of this folder) the package extension
# ext/SmartWireInterfacesExt.jl loads the same methods by itself.
module SmartWireInterfaces
import DBInterface, Tables
import ..SmartWire
include("interfaces.jl")
end
