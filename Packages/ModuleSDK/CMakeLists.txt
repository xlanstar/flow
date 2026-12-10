# flow_module.h for CMake projects (SDK/cpp/template): target_link_libraries(<target> PRIVATE FlowModule::ABI).
cmake_minimum_required(VERSION 3.24)
project(FlowModuleSDK LANGUAGES NONE)
add_library(FlowModuleABI INTERFACE)
target_include_directories(FlowModuleABI INTERFACE ${CMAKE_CURRENT_LIST_DIR}/Sources/FlowModuleABI/include)
add_library(FlowModule::ABI ALIAS FlowModuleABI)
