cmake_minimum_required(VERSION 3.24)
set(CMAKE_OSX_DEPLOYMENT_TARGET 26.0)
project(MyModule LANGUAGES CXX)

# flow_module.h, from the SDK of this version.
include(FetchContent)
FetchContent_Declare(flow_module_sdk GIT_REPOSITORY https://github.com/xlanstar/flow-module-sdk GIT_TAG 0.3.0 GIT_SHALLOW TRUE)
FetchContent_MakeAvailable(flow_module_sdk)

# `flow-module build` packs it with flowmodule.json into a .flowmodule.
add_library(MyModule SHARED Sources/MyModule.cpp)
target_compile_features(MyModule PRIVATE cxx_std_20)
target_include_directories(MyModule PUBLIC ${flow_module_sdk_SOURCE_DIR}/Sources/FlowModuleABI/include)
set_target_properties(MyModule PROPERTIES CXX_VISIBILITY_PRESET hidden)

enable_testing()
add_executable(MyModuleTests Tests/MyModuleTests.cpp)
target_link_libraries(MyModuleTests PRIVATE MyModule)
target_compile_features(MyModuleTests PRIVATE cxx_std_20)
add_test(NAME MyModuleTests COMMAND MyModuleTests)
