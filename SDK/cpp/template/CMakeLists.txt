cmake_minimum_required(VERSION 3.24)
set(CMAKE_OSX_DEPLOYMENT_TARGET 26.0)
project(MyModule LANGUAGES CXX)

# flow_module.h as FlowModule::ABI, from the SDK of this version.
include(FetchContent)
FetchContent_Declare(flow_module_sdk GIT_REPOSITORY https://github.com/xlanstar/flow-module-sdk GIT_TAG 0.3.0 GIT_SHALLOW TRUE)
FetchContent_MakeAvailable(flow_module_sdk)

# `flow-module build` packs it with flowmodule.json into a .flowmodule. Display Graph nodes call Metal: write them in
# Objective-C++ with ARC, e.g. Sources/MyModule.mm, with
#   project(MyModule LANGUAGES CXX OBJCXX)
#   target_compile_options(MyModule PRIVATE -fobjc-arc)
#   target_link_libraries(MyModule PRIVATE "-framework Metal" "-framework Foundation")
#   set_target_properties(MyModule PROPERTIES OBJCXX_VISIBILITY_PRESET hidden)
add_library(MyModule SHARED Sources/MyModule.cpp)
target_compile_features(MyModule PRIVATE cxx_std_20)
target_link_libraries(MyModule PRIVATE FlowModule::ABI)
set_target_properties(MyModule PROPERTIES CXX_VISIBILITY_PRESET hidden)

enable_testing()
add_executable(MyModuleTests Tests/MyModuleTests.cpp)
target_link_libraries(MyModuleTests PRIVATE MyModule FlowModule::ABI)
target_compile_features(MyModuleTests PRIVATE cxx_std_20)
add_test(NAME MyModuleTests COMMAND MyModuleTests)
# A crash would wait for its report: fail instead.
set_tests_properties(MyModuleTests PROPERTIES TIMEOUT 30)
