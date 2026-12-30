# Read-only, opt-in Android sampling. The recorder and direct ADB use the
# same script. Only the package name is supplied by the caller.
{
    while read -r label ticks; do
        case "$label" in
            cpu) printf 'cpu %s\n' "$ticks" ;;
            cpu[0-9]*) printf 'XPIN_CORE=%s %s\n' "${label#cpu}" "$ticks" ;;
            *) break ;;
        esac
    done < /proc/stat

    # Only accept an unambiguous main process. A comm field can contain
    # spaces and ')' so strip through the last closing parenthesis.
    pid=$(pidof "$xpin_pkg")
    case "$pid" in
        ''|*[!0-9]*) ;;
        *)
            if read -r stat < "/proc/$pid/stat" && [ "${stat%% *}" = "$pid" ]; then
                suffix=${stat##*) }
                if [ "$suffix" != "$stat" ]; then
                    set -f
                    set -- $suffix
                    set +f
                    [ "$#" -ge 20 ] && printf 'XPIN_PROC=%s %s %s %s\n' "$pid" "${20}" "${12}" "${13}"
                fi
            fi
            while read -r label value unit; do
                if [ "$label" = "VmRSS:" ] && [ "$unit" = kB ]; then
                    printf 'XPIN_RSS_KB=%s\n' "$value"
                    break
                fi
            done < "/proc/$pid/status"
            ;;
    esac

    for core in /sys/devices/system/cpu/cpu[0-9]*; do
        if read -r khz < "$core/cpufreq/scaling_cur_freq" || read -r khz < "$core/cpufreq/cpuinfo_cur_freq"; then
            printf 'XPIN_KHZ=%s %s\n' "${core##*cpu}" "$khz"
        fi
    done

    kgsl=/sys/class/kgsl/kgsl-3d0
    for node in "$kgsl/gpuclk" "$kgsl/devfreq/cur_freq" /sys/class/devfreq/*gpu/cur_freq /sys/class/devfreq/*mali/cur_freq; do
        if read -r hz < "$node"; then
            printf 'XPIN_GPU_HZ=%s\n' "$hz"
            break
        fi
    done
    if read -r busy < "$kgsl/gpu_busy_percentage"; then
        printf 'XPIN_GPU_PERCENT=%s\n' "$busy"
    else
        for node in /sys/class/devfreq/*gpu/load /sys/class/devfreq/*mali/load; do
            read -r load < "$node" || continue
            case "$load" in *%*) printf 'XPIN_GPU_PERCENT=%s\n' "${load%%%*}"; break ;; esac
        done
    fi

    for zone in /sys/class/thermal/thermal_zone*; do
        read -r name < "$zone/type" || continue
        case "$name" in
            gpu|gpu-therm|gpu-thermal|gpu[0-9]|gpu[0-9]-therm|gpu[0-9]-thermal|gpu[0-9]-usr|gpu[0-9]-*-usr|gpuss-[0-9]-usr|gpuss[0-9]-usr|gpu-sensor[0-9]*)
                read -r temp < "$zone/temp" && printf 'XPIN_GPU_MC=%s\n' "$temp" ;;
        esac
    done
    :
} 2>/dev/null
