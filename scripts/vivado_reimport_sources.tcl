# ==============================================================================
# CrocoScale SoC -- Vivado Clean In-Place Source Reimport, OOC & Build Script
# ==============================================================================
# Usage in Vivado GUI Tcl Console (reimport only):
#   source <repo_root>/scripts/vivado_reimport_sources.tcl
#
# Usage in Vivado GUI Tcl Console (reimport + full synth/impl/bitstream):
#   set vivado_reimport_build 1; source <repo_root>/scripts/vivado_reimport_sources.tcl
#
# Usage in Vivado Batch Mode (headless VCU118 bitstream build):
#   vivado -mode batch -source <repo_root>/scripts/vivado_reimport_sources.tcl \
#       -tclargs --project <path/to/CrocoScale_SoC.xpr> --build --jobs 8
# ==============================================================================

set script_dir [file dirname [file normalize [info script]]]
set repo_root  [file dirname $script_dir]

# Parse optional CLI arguments (-tclargs) and interactive Tcl overrides
set do_build   0
set build_jobs 8
set proj_path  ""

if {[info exists vivado_reimport_build] && $vivado_reimport_build} {
    set do_build 1
    unset vivado_reimport_build
}
if {[info exists vivado_reimport_jobs]} {
    set build_jobs $vivado_reimport_jobs
    unset vivado_reimport_jobs
}

if {[info exists argv] && [llength $argv] > 0} {
    set idx 0
    while {$idx < [llength $argv]} {
        set tok [lindex $argv $idx]
        if {$tok eq "--build" || $tok eq "build"} {
            set do_build 1
        } elseif {$tok eq "--jobs" && ($idx + 1) < [llength $argv]} {
            incr idx
            set build_jobs [lindex $argv $idx]
        } elseif {$tok eq "--project" && ($idx + 1) < [llength $argv]} {
            incr idx
            set proj_path [file normalize [lindex $argv $idx]]
        }
        incr idx
    }
}

if {[llength [get_projects -quiet]] == 0} {
    if {$proj_path eq "" || ![file exists $proj_path]} {
        error "No Vivado project is open. Open CrocoScale_SoC.xpr or pass: -tclargs --project <path/to/CrocoScale_SoC.xpr>"
    }
    puts "==> Opening project: $proj_path"
    open_project $proj_path
}

puts "=================================================================="
puts ">>> Starting CrocoScale SoC Clean Source Reimport & OOC Setup <<<"
puts "=================================================================="

# Clear existing simulation sources from sim_1 (preserves files on disk)
puts "==> Clearing current simulation sources from sim_1..."
set old_sim_files [get_files -quiet -of_objects [get_filesets sim_1]]
if {[llength $old_sim_files] > 0} {
    remove_files -fileset sim_1 $old_sim_files
    puts "    Removed [llength $old_sim_files] old simulation files from sim_1."
}

# Clear existing OOC blocksets and design sources from sources_1 (preserves files on disk)
puts "==> Clearing existing OOC blocksets and design sources from sources_1..."
set ooc_modules [list \
    neorv32_axi_wrapper \
    FLUT51PSDM \
    AXIL_S_IO_W \
    AXI_M_IO_W \
    EXT_PMOD \
    NPU_ACCUM_N \
    NPU_ACCUM_S \
    NPU_CTRL_CFG \
    NPU_SLICE \
    N_term_IO_W \
    N_term_NPU_SLICE \
    SOC_DEBUG_IO \
    S_term_IO_W \
    S_term_NPU_SLICE \
]
foreach mod $ooc_modules {
    if {[get_filesets -quiet $mod] ne ""} {
        catch { delete_fileset [get_filesets $mod] }
        puts "    Removed existing OOC blockset '$mod' for clean re-creation."
    }
}

set old_src_files [get_files -quiet -of_objects [get_filesets sources_1]]
if {[llength $old_src_files] > 0} {
    remove_files -fileset sources_1 $old_src_files
    puts "    Removed [llength $old_src_files] old design source references from sources_1."
}

# Recursively resolve FILE_LISTS/vivado/soc_vivado.f in-place (zero ifdefs)
puts "==> Adding curated Vivado Verilog/SystemVerilog sources in-place..."

proc resolve_filelist {flist_path repo_root visited_var} {
    upvar 1 $visited_var visited
    set norm_flist [file normalize $flist_path]
    if {[lsearch -exact $visited $norm_flist] != -1 || ![file exists $norm_flist]} {
        return [list]
    }
    lappend visited $norm_flist
    set flist_dir [file dirname $norm_flist]
    set result [list]

    set fp [open $norm_flist r]
    while {[gets $fp line] >= 0} {
        set line [string trim $line]
        if {$line eq "" || [string match "#*" $line] || [string match "//*" $line]} {
            continue
        }
        if {[regexp {^-[fc]\s+(\S+)} $line -> sub_rel]} {
            set cand1 [file normalize "$flist_dir/$sub_rel"]
            set cand2 [file normalize "$repo_root/FILE_LISTS/$sub_rel"]
            set cand3 [file normalize "$repo_root/$sub_rel"]
            if {[file exists $cand1]} {
                set sub_files [resolve_filelist $cand1 $repo_root visited]
            } elseif {[file exists $cand2]} {
                set sub_files [resolve_filelist $cand2 $repo_root visited]
            } else {
                set sub_files [resolve_filelist $cand3 $repo_root visited]
            }
            foreach sf $sub_files {
                if {[lsearch -exact $result $sf] == -1} {
                    lappend result $sf
                }
            }
        } else {
            set abs_path [file normalize "$repo_root/$line"]
            if {[file exists $abs_path]} {
                if {[lsearch -exact $result $abs_path] == -1} {
                    lappend result $abs_path
                }
            } else {
                puts "    WARNING: File not found on disk: $abs_path"
            }
        }
    }
    close $fp
    return $result
}

set visited_flists [list]
set v_files [resolve_filelist "$repo_root/FILE_LISTS/vivado/soc_vivado.f" $repo_root visited_flists]

if {[llength $v_files] > 0} {
    add_files -norecurse $v_files
    puts "    Added [llength $v_files] curated Verilog/SystemVerilog files from FILE_LISTS/vivado/soc_vivado.f."
}

# Add NEORV32 CPU complex VHDL sources in library 'neorv32'
puts "==> Adding NEORV32 VHDL sources..."
set vhdl_core [glob -nocomplain "$repo_root/RTL/CPU/core/*.vhd"]
set vhdl_boot [list \
    [file normalize "$repo_root/RTL/CPU/bootloader/neorv32_bootrom_image.vhd"] \
]
set vhdl_neorv32 [concat $vhdl_core $vhdl_boot]

if {[llength $vhdl_neorv32] > 0} {
    add_files -norecurse $vhdl_neorv32
    set_property library neorv32 [get_files $vhdl_neorv32]
    puts "    Added [llength $vhdl_neorv32] NEORV32 VHDL files with library 'neorv32'."
}

# Place AXI wrapper and XBUS bridge in xil_defaultlib so entity work.xbus2axi4_bridge resolves
set vhdl_bridge  [file normalize "$repo_root/RTL/CPU/system_integration/xbus2axi4_bridge.vhd"]
set vhdl_wrapper [file normalize "$repo_root/RTL/Integration/neorv32_axi_wrapper.vhd"]
set vhdl_integ   [list $vhdl_bridge $vhdl_wrapper]

if {[llength $vhdl_integ] > 0} {
    add_files -norecurse $vhdl_integ
    set_property library xil_defaultlib [get_files $vhdl_integ]
    puts "    Added NEORV32 AXI wrapper and xbus2axi4_bridge in library 'xil_defaultlib'."
}

# Add soft-logic controllers, boundary harness, and V2 testbenches to sim_1
puts "==> Adding Soft-Logic controllers, boundary harness, and testbenches to sim_1..."
set sim_only_files [concat \
    [glob -nocomplain "$repo_root/SOFT_LOGIC/minimal/*.sv"] \
    [glob -nocomplain "$repo_root/SOFT_LOGIC/flex/*.sv"] \
    [glob -nocomplain "$repo_root/TEST/NPU/TestBenches/*.sv"] \
    [glob -nocomplain "$repo_root/TEST/SOC/TestBenches/*.sv"] \
    [glob -nocomplain "$repo_root/TEST/eFPGA_Subsystem/TestBenches/*.sv"] \
    [list \
        [file normalize "$repo_root/RTL/AXI_LIB/axi_ram.v"] \
        [file normalize "$repo_root/TEST/SoftLogic/common/efpga_boundary_harness.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/common/load_fabric_bitstream.svh"] \
        [file normalize "$repo_root/TEST/SoftLogic/flex/eFPGA_top_flex_harness.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/minimal/system/tb_npu_minimal_functional.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/minimal/system/tb_npu_minimal_benchmark.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/flex/system/tb_npu_flex_functional.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/flex/system/tb_npu_flex_crossbar_stress.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/flex/system/tb_npu_flex_3x3_benchmark.sv"] \
        [file normalize "$repo_root/TEST/SoftLogic/flex/system/tb_npu_flex_yolo_tiny.sv"] \
    ] \
]
foreach sf $sim_only_files {
    if {[file exists $sf]} {
        add_files -fileset sim_1 -norecurse $sf
    }
}
set_property include_dirs [list [file normalize "$repo_root/TEST/SoftLogic/common"]] [get_filesets sim_1]
puts "    Added Soft-Logic controllers, boundary harness, and all testbenches to sim_1."

# Exclude full FABulous fabric top and UltraRAM wrapper from sim_1 so simulation resolves behavioral models
set fab_synth_only [list \
    [file normalize "$repo_root/FABulousProject/CrocoScale_Fabric/Fabric/eFPGA_top.v"] \
    [file normalize "$repo_root/FABulousProject/CrocoScale_Fabric/Fabric/eFPGA.v"] \
    [file normalize "$repo_root/VIVADO/axi_ram.v"] \
]
foreach ff $fab_synth_only {
    set fobj [get_files -quiet -of_objects [get_filesets sources_1] $ff]
    if {$fobj ne ""} {
        set_property used_in_simulation false $fobj
    }
}
puts "    Marked real eFPGA_top.v, eFPGA.v, and VIVADO/axi_ram.v as USED_IN_SIMULATION = 0."

# Link VCU118 physical, timing, and eFPGA loop constraints in-place
puts "==> Linking VCU118 physical, timing, and eFPGA loop constraints in-place..."
set proj_dir [get_property DIRECTORY [current_project]]

set old_constrs_files [get_files -quiet -of_objects [get_filesets constrs_1]]
if {[llength $old_constrs_files] > 0} {
    remove_files -fileset constrs_1 $old_constrs_files
    puts "    Removed [llength $old_constrs_files] old constraint references from constrs_1."
}

set active_xdc_files [list \
    [file normalize "$repo_root/VIVADO/efpga_loops.xdc"] \
    [file normalize "$repo_root/VIVADO/vcu118.xdc"] \
]
foreach xf $active_xdc_files {
    if {[file exists $xf]} {
        add_files -fileset constrs_1 -norecurse $xf
        set_property IS_ENABLED true [get_files -of_objects [get_filesets constrs_1] $xf]
        puts "    Linked active constraint file: $xf"
    } else {
        puts "    WARNING: Constraint file not found: $xf"
    }
}

set nexys_xdc [file normalize "$repo_root/VIVADO/nexys_video.xdc"]
if {[file exists $nexys_xdc]} {
    add_files -fileset constrs_1 -norecurse $nexys_xdc
    set_property IS_ENABLED false [get_files -of_objects [get_filesets constrs_1] $nexys_xdc]
    puts "    Linked Nexys Video constraint file (IS_ENABLED = false): $nexys_xdc"
}

# Configure top module (filelist-driven, zero compiler defines required)
puts "==> Configuring top module (crocoscale_soc_vcu118)..."
set_property verilog_define {} [get_filesets sources_1]
set_property verilog_define {} [get_filesets sim_1]
set_property top crocoscale_soc_vcu118 [get_filesets sources_1]
update_compile_order -fileset sources_1

# Configure portable simulation MEM_DIR plusarg and fast xsim defaults
puts "==> Configuring simulation MEM_DIR plusarg and xsim performance flags..."
set golden_dir [file normalize "$repo_root/TEST/GoldenReference"]
set_property -dict [list \
    xsim.elaborate.debug_level {off} \
    xsim.simulate.log_all_signals {false} \
    xsim.simulate.xsim.more_options "-testplusarg MEM_DIR=$golden_dir" \
] [get_filesets sim_1]

# Attach DRC crash prevention hook (disable_drc.tcl) and clear stale checkpoints
puts "==> Attaching DRC loop & stack overflow crash prevention hook..."
set drc_hook [file normalize "$repo_root/scripts/disable_drc.tcl"]
if {![file exists $drc_hook]} {
    set drc_hook [file normalize "$proj_dir/disable_drc.tcl"]
}

if {[file exists $drc_hook]} {
    set_property STEPS.OPT_DESIGN.TCL.PRE                 $drc_hook [get_runs impl_1]
    set_property STEPS.PLACE_DESIGN.TCL.PRE               $drc_hook [get_runs impl_1]
    set_property STEPS.PHYS_OPT_DESIGN.TCL.PRE            $drc_hook [get_runs impl_1]
    set_property STEPS.ROUTE_DESIGN.TCL.PRE               $drc_hook [get_runs impl_1]
    set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.TCL.PRE $drc_hook [get_runs impl_1]
    puts "    Attached disable_drc.tcl to OPT, PLACE, PHYS_OPT, ROUTE, and POST_ROUTE_PHYS_OPT on impl_1."
} else {
    puts "    WARNING: disable_drc.tcl not found at $drc_hook!"
}

catch {
    set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs synth_1]
    set_property INCREMENTAL_CHECKPOINT "" [get_runs synth_1]
    set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs impl_1]
    set_property INCREMENTAL_CHECKPOINT "" [get_runs impl_1]
}
foreach r [get_runs] {
    catch { reset_run $r }
}
puts "    Cleared stale incremental checkpoints and reset synthesis/implementation/OOC runs."

catch { set_property IS_ENABLED false [get_report_configs -quiet -of_objects [get_runs impl_1] impl_1_opt_report_drc_0] }

# Configure Out-Of-Context (OOC) modules for CPU complex and active FABulous tiles
puts "==> Configuring Out-Of-Context (OOC) modules..."
foreach mod $ooc_modules {
    if {[get_filesets -quiet $mod] eq ""} {
        if {[catch {create_fileset -blockset -define_from $mod $mod} err]} {
            puts "    \[INFO\] OOC blockset for '$mod': $err"
        } else {
            puts "    \[OK\] Configured OOC blockset for: $mod"
        }
    } else {
        puts "    \[OK\] OOC blockset '$mod' already exists."
    }
}

# Ensure xbus2axi4_bridge is present inside the neorv32_axi_wrapper OOC blockset
if {[get_filesets -quiet neorv32_axi_wrapper] ne ""} {
    set cur_block_files [get_files -quiet -of_objects [get_filesets neorv32_axi_wrapper]]
    if {[lsearch -exact $cur_block_files $vhdl_bridge] == -1} {
        add_files -fileset neorv32_axi_wrapper -norecurse $vhdl_bridge
        set_property library xil_defaultlib [get_files -of_objects [get_filesets neorv32_axi_wrapper] $vhdl_bridge]
        puts "    \[OK\] Added xbus2axi4_bridge to OOC blockset 'neorv32_axi_wrapper'."
    }
}

update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

puts "=================================================================="
puts ">>> Setup Complete! Curated sources linked with OOC & DRC hooks. <<<"
puts "=================================================================="

if {$do_build} {
    puts "=================================================================="
    puts ">>> Launching VCU118 Synthesis -> Implementation -> Bitstream  <<<"
    puts ">>> Jobs: $build_jobs                                          <<<"
    puts "=================================================================="

    launch_runs synth_1 -jobs $build_jobs
    wait_on_run synth_1
    if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
        error "synth_1 failed: [get_property STATUS [get_runs synth_1]]"
    }

    launch_runs impl_1 -to_step write_bitstream -jobs $build_jobs
    wait_on_run impl_1
    if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
        error "impl_1 failed: [get_property STATUS [get_runs impl_1]]"
    }

    set bit_out [file join [get_property DIRECTORY [get_runs impl_1]] "crocoscale_soc_vcu118.bit"]
    puts "=================================================================="
    puts ">>> VCU118 Bitstream Complete: $bit_out"
    puts "=================================================================="
}
