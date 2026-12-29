# Host clipboard, PDF and CAD APIs outside the UI process. Build only the
# native helpers, directly from source, into the Flutter build directory.
get_filename_component(HELPERS "${CMAKE_CURRENT_SOURCE_DIR}/../desktop" ABSOLUTE)
set(HELPER_BIN "${CMAKE_CURRENT_BINARY_DIR}/helpers")
file(TO_NATIVE_PATH "${HELPERS}" HELPER_SOURCE)
file(TO_NATIVE_PATH "${HELPER_BIN}" OUTPUT_BIN)
set(FRAMEWORK "$ENV{WINDIR}\\Microsoft.NET\\Framework64\\v4.0.30319")
set(CSC "${FRAMEWORK}\\csc.exe")
find_program(DOTNET dotnet.exe)
if(NOT EXISTS "${CSC}" OR NOT DOTNET)
  message(FATAL_ERROR "SyncDesk requires .NET Framework 4.x and .NET 10 SDK")
endif()

file(MAKE_DIRECTORY "${HELPER_BIN}")
add_custom_command(OUTPUT "${HELPER_BIN}/clipboard.exe"
  COMMAND "${CMAKE_COMMAND}" -E env --unset=LIB "${CSC}"
    /nologo /target:exe /platform:x64 /optimize+ /codepage:65001
    /r:System.Web.Extensions.dll "/out:${OUTPUT_BIN}\\clipboard.exe"
    "${HELPER_SOURCE}\\Clipboard.cs"
  DEPENDS "${HELPERS}/Clipboard.cs" VERBATIM)

foreach(NS Foundation Data Graphics Media Storage UI)
  list(APPEND WINMD "/r:$ENV{WINDIR}\\System32\\WinMetadata\\Windows.${NS}.winmd")
endforeach()
add_custom_command(OUTPUT "${HELPER_BIN}/thumbnail.exe"
  COMMAND "${CMAKE_COMMAND}" -E env --unset=LIB "${CSC}"
    /nologo /target:exe /platform:x64 /optimize+ /codepage:65001
    "/r:${FRAMEWORK}\\System.Runtime.dll"
    "/r:${FRAMEWORK}\\System.Runtime.WindowsRuntime.dll"
    ${WINMD} "/out:${OUTPUT_BIN}\\thumbnail.exe" "${HELPER_SOURCE}\\Thumbnail.cs"
  DEPENDS "${HELPERS}/Thumbnail.cs" VERBATIM)

# dotnet tracks transitive changes to the CAD engine, licensing and native libs.
add_custom_target(SyncDeskHelpers
  COMMAND "${DOTNET}" publish "${HELPERS}/cad/SyncDesk.Cad.csproj"
    -c Release -r win-x64 --self-contained true -o "${HELPER_BIN}/cad" --nologo
  DEPENDS "${HELPER_BIN}/thumbnail.exe" "${HELPER_BIN}/clipboard.exe"
  VERBATIM)
add_dependencies(${BINARY_NAME} SyncDeskHelpers)
install(DIRECTORY "${HELPER_BIN}/" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}/bin"
  COMPONENT Runtime PATTERN "*.pdb" EXCLUDE)
