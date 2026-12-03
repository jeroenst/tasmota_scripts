# Input List
# 0 = Thermostat Livingroom
# 1 = Thermostat Bathroom
# 6 = Heat Switch
# 7 = Cool Switch

# Output List
# 0 = Cool
# 1 = Heat
# 2 = DHW
# 3 = Valve Livingroom
# 4 = Valve Bathroom
# 5 = Pump CH
# 6 = Booster

import mqtt
import string
import json
import persist

class HeatPumpController : Driver
    var remote_heat_request
    var outside_temperature
    var inlet_temperature
    var outlet_temperature
    var backupheater_temperature
    var boiler_temperature
    var water_pressure
    var water_flowrate
    var compressor_frequency
    var energy_state
    var emergency_stop_active
    var dhw_stop_active
    var remote_heatcool_mode
    var operation_mode
    var modbus_queue
    var send_index
    var energy_state_map
    var dhw_setpoint
    var circuit1_shift
    var output_power
    var dhw_booster_on
    var pump_run
    var mqtt_connected_old
    var circuit1_setpoint
    var lowwatertemp_heating
    var dhw_heating_active
    var desinfection_active
    var boiler_bottom_temperature
    var no_ntp_ticks
    var booster_active

    # Store switch states for UI display
    var switchinput_livingroom
    var switchinput_bathroom
    var switchinput_mode_selector

    # init(): Constructor equivalent in Tasmota Berry. 
    # Sets initial states, defines MQTT subscriptions, and launches cyclic timers.
    def init()
        tasmota.log("HP-Ctrl: Initializing Heat Pump Controller...", 2)
        
        self.remote_heat_request = false
        self.outside_temperature = nil
        self.inlet_temperature = nil
        self.outlet_temperature = nil
        self.backupheater_temperature = nil
        self.boiler_temperature = nil
        self.water_pressure = nil
        self.water_flowrate = nil
        self.compressor_frequency = nil
        self.energy_state = nil
        self.emergency_stop_active = false
        self.dhw_stop_active = false
        self.dhw_booster_on = false
        self.remote_heatcool_mode = "switch"
        self.operation_mode = "Idle"
        self.modbus_queue = []
        self.send_index = 0
        self.dhw_setpoint = nil
        self.circuit1_shift = nil
        self.output_power = nil
        self.pump_run = false
        self.mqtt_connected_old = false
        self.circuit1_setpoint = nil
        self.lowwatertemp_heating = false
        self.dhw_heating_active = nil
        self.desinfection_active = nil
        self.boiler_bottom_temperature = nil
        self.no_ntp_ticks = 0
        self.booster_active = nil

        # Initialize UI switch labels
        self.switchinput_livingroom = "Off"
        self.switchinput_bathroom = "Off"
        self.switchinput_mode_selector = "Off"
        
        # Mapping for SG Ready / Energy states read from Modbus
        self.energy_state_map = [
            "Not Use", "Forced Off (SG1)", "Normal Operation", 
            "On-Recommendation (SG2)", "On-Command (SG1+2)", 
            "On-Command Step 2", "On-Recommendation Step 1", 
            "Energy Saving", "Super Energy Saving"
        ]

        # MQTT Subscriptions
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/heatrequest", def (t, i, p) self.remote_heat_request = (p == "1") end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/energystate", def (t, i, p) self.mqtt_energy_state(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/circuit1shift", def (t, i, p) self.mqtt_circuit1_shift(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/dhwsetpoint", def (t, i, p) self.mqtt_dhw_setpoint(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/dhwtriggerdesinfection", def (t, i, p) self.mqtt_dhw_trigger_desinfection(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/silentmode", def (t, i, p) self.mqtt_silent_mode(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/remotestop", def (t, i, p) self.mqtt_emergency_stop(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/dhwstop", def (t, i, p) self.mqtt_dhw_stop(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/heatcoolmode", def (t, i, p) self.mqtt_heatcool_mode(p) end)
        mqtt.subscribe("home/TASMOTA-HEATPUMP/berrycmd/dhwboosteron", def (t, i, p) self.mqtt_dhw_booster_on(p) end)
        
        tasmota.add_rule("ModbusReceived", def (value) self.modbus_received(value) end)
        
        tasmota.set_timer(10000, def () self.control_loop() end)
        tasmota.set_timer(1000, def () self.modbus_loop() end)
        if (!mqtt.connected())
            tasmota.set_timer(600000, def () self.mqtt_disconnected_timer() end, 1)
        end
        self.run_pump()
    end

    # control_loop(): Evaluates logical conditions every 10 seconds.
    # Reads physical switches and sets the relay outputs.
    def control_loop()
        tasmota.set_timer(10000, def () self.control_loop() end)
        
        var inputs = tasmota.get_switches()
        var outputs = tasmota.get_power()
        
        if (!mqtt.connected() && self.mqtt_connected_old)
          # After 10 minutes of disconnection from mqtt call mqtt_disconnected_timer
          tasmota.set_timer(600000, def () self.mqtt_disconnected_timer() end, 1)
        elif (mqtt.connected() && !self.mqtt_connected_old)
          tasmota.remove_timer(1)
        end
        self.mqtt_connected_old = mqtt.connected()
        
        # Read physical switch states
        var thermostat_livingroom = inputs[0]
        var thermostat_bathroom   = inputs[1]
        var heating_mode_switch   = inputs[6]
        var cooling_mode_switch   = inputs[7]

        # Update UI labels for switches
        self.switchinput_livingroom = thermostat_livingroom ? "On" : "Off"
        self.switchinput_bathroom = thermostat_bathroom ? "On" : "Off"
        if (heating_mode_switch) self.switchinput_mode_selector = "Heat"
        elif (cooling_mode_switch) self.switchinput_mode_selector = "Cool"
        else self.switchinput_mode_selector = "Off" end

        # Temporary variables for logic
        var heatpump_heating = false
        var heatpump_cooling = false
        var heatpump_dhw = true
        var valve_livingroom = false
        var valve_bathroom = false
        
        # Main logic based on the 3-way switch
        if (heating_mode_switch)
            if (thermostat_livingroom) 
                valve_livingroom = true
                heatpump_heating = true 
            end
            if (thermostat_bathroom) 
                valve_bathroom = true
                heatpump_heating = true 
            end
            if (self.remote_heat_request) 
                heatpump_heating = true 
            end
        elif (cooling_mode_switch)
            if (!thermostat_livingroom) 
                valve_livingroom = true
                heatpump_cooling = true 
            end
        end

        if (self.emergency_stop_active)
            heatpump_heating = false
            heatpump_cooling = false
            heatpump_dhw = false
            self.dhw_booster_on = false
        end

        if (self.dhw_stop_active)
            heatpump_dhw = false
            self.dhw_booster_on = false
        end

        var waterpump_central_heating = (heatpump_heating || heatpump_cooling || self.pump_run)
        valve_livingroom = valve_livingroom || self.pump_run
        valve_bathroom = valve_bathroom || self.pump_run

        if (self.remote_heatcool_mode == "coolstop")
            heatpump_cooling = false
        elif (self.remote_heatcool_mode == "heatstop")
            heatpump_heating = false
        elif (self.remote_heatcool_mode == "stop")
            heatpump_heating = false
            heatpump_cooling = false
        end

        # To prevent to low water temperature preventing defrost during low outside temperature
        # start heating when inlet temperature is < 20 if the water is still warm enough the heatpump wil not start
        # this overrides emergency stop because a stop could create an emergency
        if (self.inlet_temperature != nil &&
            self.outside_temperature != nil &&
            self.inlet_temperature < 200 &&
            self.outside_temperature < 100)
            self.lowwatertemp_heating = true
        end

        if (self.lowwatertemp_heating)
            heatpump_heating = true
            heatpump_cooling = false
            valve_livingroom = false
            valve_bathroom = false
            waterpump_central_heating = false

            if (self.inlet_temperature != nil && self.inlet_temperature > 220)
                # Stop when inlet is 28 degrees
                if (self.inlet_temperature > 280)
                    self.lowwatertemp_heating = false
                end

                # Stop if the compressor is not running anymore, this means the water is warm enough
                if (self.compressor_frequency != nil && self.compressor_frequency == 0) 
                    self.lowwatertemp_heating = false
                end
            end
        end
        ###

        if (heatpump_heating) self.operation_mode = "Heating"
        elif (heatpump_cooling) self.operation_mode = "Cooling"
        else self.operation_mode = "Idle" end

        # Apply Relay outputs
        if (outputs[0] != heatpump_cooling)            tasmota.set_power(0, heatpump_cooling) end
        if (outputs[1] != heatpump_heating)            tasmota.set_power(1, heatpump_heating) end
        if (outputs[2] != heatpump_dhw)                tasmota.set_power(2, heatpump_dhw) end
        if (outputs[3] != valve_livingroom)            tasmota.set_power(3, valve_livingroom) end
        if (outputs[4] != valve_bathroom)              tasmota.set_power(4, valve_bathroom) end
        if (outputs[5] != waterpump_central_heating)   tasmota.set_power(5, waterpump_central_heating) end
        if (outputs[6] != self.dhw_booster_on)         tasmota.set_power(6, self.dhw_booster_on) end

        # Trigger DHW disinfection every 8 days, or if the NTP time is not available, start after the first 24 hours
        var now = tasmota.rtc()['utc']
        if (now > 1700000000)
            self.no_ntp_ticks = 0
            var schedule_time = nil
            if (persist.has("last_disinfection_time"))
                schedule_time = persist.last_disinfection_time
            end
            if (schedule_time == nil)
                if (persist.has("disinfection_schedule_start_time"))
                    schedule_time = persist.disinfection_schedule_start_time
                else
                    # Start the schedule without treating startup as a disinfection.
                    schedule_time = now
                    persist.disinfection_schedule_start_time = now
                    persist.save()
                end
            end
            if ((now - schedule_time) >= 691200)
                if (self.dhw_stop_active) self.mqtt_dhw_stop("0") end
                self.mqtt_dhw_trigger_desinfection("1")
            end
        else
            # control_loop runs every 10s -> 8640 ticks = 24h, 69120 ticks = 8 days
            self.no_ntp_ticks += 1
            if (self.no_ntp_ticks == 8640 || (self.no_ntp_ticks > 8640 && (self.no_ntp_ticks - 8640) % 69120 == 0))
                if (self.dhw_stop_active) self.mqtt_dhw_stop("0") end
                self.mqtt_dhw_trigger_desinfection("1")
            end
        end
    end

    # modbus_loop(): Orchestrates Modbus traffic (polls registers or sends commands)
    def modbus_loop()
        tasmota.set_timer(2000, def () self.modbus_loop() end)

        if (size(self.modbus_queue) > 0)
            var command = self.modbus_queue.pop(0)
            tasmota.cmd("modbussend " + command)
            return
        end
        var poll_commands = [
            '{"deviceaddress": 1, "functioncode": 1, "startaddress": 0, "type": "bit", "count": 6}',
            '{"deviceaddress": 1, "functioncode": 2, "startaddress": 0, "type": "bit", "count": 17}',
            '{"deviceaddress": 1, "functioncode": 3, "startaddress": 0, "type": "int16", "count": 10}',
            '{"deviceaddress": 1, "functioncode": 4, "startaddress": 0, "type": "int16", "count": 15}',
            '{"deviceaddress": 1, "functioncode": 4, "startaddress": 16, "type": "int16", "count": 9}',
            '{"deviceaddress": 1, "functioncode": 4, "startaddress": 34, "type": "int16", "count": 18}'
        ]
        tasmota.cmd("modbussend " + poll_commands[self.send_index])
        self.send_index = (self.send_index + 1) % size(poll_commands)
    end

    def mqtt_energy_state(payload)
        var value = int(number(payload))
        if (value != nil && value >= 0 && value <= 8 && size(self.modbus_queue) < 10 && value != self.energy_state)
            var command = string.format('{"deviceaddress": 1, "functioncode": 6, "startaddress": 9, "type": "int16", "count": 1, "values": [%d]}', value)
            self.modbus_queue.push(command)
        end
    end

    def mqtt_circuit1_shift(payload)
        var value = int(number(payload))
        if (value != nil && value >= -20 && value <= 20 && size(self.modbus_queue) < 10 && value != self.circuit1_shift)
            var command = string.format('{"deviceaddress": 1, "functioncode": 6, "startaddress": 4, "type": "int16", "count": 1, "values": [%d]}', value)
            self.modbus_queue.push(command)
        end
    end

    def mqtt_dhw_setpoint(payload)
        var value = int(number(payload))
        if (value != nil && value >= 0 && value <= 80 && size(self.modbus_queue) < 10 && value != self.dhw_setpoint)
            var command = string.format('{"deviceaddress": 1, "functioncode": 6, "startaddress": 8, "type": "int16", "count": 1, "values": [%d]}', value * 10)
            self.modbus_queue.push(command)
        end
    end

    def mqtt_dhw_trigger_desinfection(payload)
        var value = int(number(payload))
        if (value == 1 && size(self.modbus_queue) < 10)
            var command = string.format('{"deviceaddress": 1, "functioncode": 5, "startaddress": 3, "type": "bit", "count": 1, "values": [1]}')
            self.modbus_queue.push(command)

            # Store the last disinfection time in persistent storage
            var now = tasmota.rtc()['utc']
            if (now > 1700000000)
                persist.last_disinfection_time = now
                persist.save()
            end
        end
    end
    
    def mqtt_silent_mode(payload)
        var value = int(number(payload)) == 1 ? 1 : 0
        if (size(self.modbus_queue) < 10)
            var command = string.format('{"deviceaddress": 1, "functioncode": 5, "startaddress": 2, "type": "bit", "count": 1, "values": [%d]}', value)
            self.modbus_queue.push(command)
        end
    end

    def mqtt_emergency_stop(payload)
        var value = int(number(payload)) == 1 ? 1 : 0
        self.emergency_stop_active = value
        if (size(self.modbus_queue) < 10)
            var command = string.format('{"deviceaddress": 1, "functioncode": 5, "startaddress": 5, "type": "bit", "count": 1, "values": [%d]}', value)
            self.modbus_queue.push(command)
        end
    end

    def mqtt_dhw_stop(payload)
        var value = int(number(payload)) == 1 ? 1 : 0
        self.dhw_stop_active = value
        if (size(self.modbus_queue) < 10)
            var command = string.format('{"deviceaddress": 1, "functioncode": 5, "startaddress": 1, "type": "bit", "count": 1, "values": [%d]}', (value == 0 ? 1 : 0))
            self.modbus_queue.push(command)
        end
    end

    def mqtt_dhw_booster_on(payload)
        self.dhw_booster_on = (int(number(payload)) == 1 ? true : false)
    end

    def mqtt_heatcool_mode(payload)
        if (payload == "stop")
          self.remote_heatcool_mode = "stop"
        elif (payload == "coolstop")
          self.remote_heatcool_mode = "coolstop"
        elif (payload == "heatstop")
          self.remote_heatcool_mode = "heatstop"
        elif (payload == "switch")
          self.remote_heatcool_mode = "switch"
        end
    end

    # modbus_received(): Parses incoming Modbus JSON responses
    def modbus_received(data)
        if (type(data) == "string")
            data = json.load(data)
        end

        if (data != nil && data['DeviceAddress'] == 1)
            var fc = data['FunctionCode']
            var sa = data['StartAddress']
            var val = data['Values']
            if (val != nil)
                if (fc == 1 && sa == 0 && size(val) >= 6)
                    self.emergency_stop_active = val[4]
                    self.dhw_stop_active = val[1] == 0 ? 1 : 0
                elif (fc == 2 && sa == 0 && size(val) >= 17)
                    self.dhw_heating_active = val[5]
                    self.desinfection_active = val[6]
                    self.booster_active = val[12]
                elif (fc == 3 && sa == 0 && size(val) >= 10)
                    self.circuit1_setpoint = val[2]
                    self.circuit1_shift = val[4]
                    self.dhw_setpoint = val[8]
                    self.energy_state = val[9]
                elif (fc == 4 && sa == 0 && size(val) >= 15)
                    self.inlet_temperature = val[2]
                    self.outlet_temperature = val[3]
                    self.backupheater_temperature = val[4]
                    self.boiler_temperature = val[5]
                    self.water_flowrate = val[8] != 50 ? val[8] : 0
                    self.outside_temperature = val[12]
                    self.water_pressure = val[13]
                    self.boiler_bottom_temperature = val[14]
                elif (fc == 4 && sa == 16 && size(val) >= 9)
                    self.compressor_frequency = val[8]
                elif (fc == 4 && sa == 34 && size(val) >= 16)
                    self.output_power = val[15]
                end
            end
        end
    end

    # web_sensor(): Injects HTML for real-time status display in the Web UI
    def web_sensor()
        var html = "<hr>"
        var mode_color = (self.operation_mode == "Heating") ? "#ffa500" : ((self.operation_mode == "Cooling") ? "#00aaff" : "white")
        
        html += string.format("{s}Operation Mode{m}<span style='color:%s;font-weight:bold'>%s</span>{e}", mode_color, self.operation_mode)

        html += string.format("{s}Mode Switch{m}%s{e}", self.switchinput_mode_selector)
        html += string.format("{s}Thermostat Livingroom{m}%s{e}", self.switchinput_livingroom)
        html += string.format("{s}Thermostat Bathroom{m}%s{e}", self.switchinput_bathroom)
        html += string.format("{s}Remote Heat Request{m}%s{e}", self.remote_heat_request ? "On" : "Off")
        html += string.format("{s}Remote DHW Booster{m}%s{e}", self.dhw_booster_on ? "On" : "Off")
        html += string.format("{s}Low Water Temp Heat Request{m}%s{e}", self.lowwatertemp_heating ? "On" : "Off")
        
        # Energy State
        if (self.energy_state != nil)
            var state_text = (self.energy_state >= 0 && self.energy_state < size(self.energy_state_map)) ? self.energy_state_map[self.energy_state] : "Unknown"
            html += string.format("{s}Energy State{m}%s (%d){e}", state_text, self.energy_state)
        else
            html += "{s}Energy State{m}-{e}"
        end
        
        var em_style = (self.emergency_stop_active) ? "color:red;font-weight:bold" : ""
        var em_label = (self.emergency_stop_active) ? "ACTIVE" : "Inactive"
        html += string.format("{s}Emergency Stop{m}<span style='%s'>%s</span>{e}", em_style, em_label)

        em_style = (self.dhw_stop_active) ? "color:red;font-weight:bold" : ""
        em_label = (self.dhw_stop_active) ? "ACTIVE" : "Inactive"
        html += string.format("{s}DHW Stop{m}<span style='%s'>%s</span>{e}", em_style, em_label)
        
        mode_color = (self.remote_heatcool_mode == "stop") ? "red" : (self.remote_heatcool_mode == "heat") ? "#ffa500" : ((self.remote_heatcool_mode == "cool") ? "#00aaff" : "white")
        em_style = (mode_color != "white") ? "color:" + mode_color + ";font-weight:bold" : ""
        html += string.format("{s}Remote Heat/Cool Mode{m}<span style='%s'>%s</span>{e}", em_style, self.remote_heatcool_mode)


        html += string.format("{s}DHW Heating Active{m}%s{e}", self.dhw_heating_active != nil ? (self.dhw_heating_active ? "Yes" : "No") : "-")
        html += string.format("{s}DHW Desinfection Active{m}%s{e}", self.desinfection_active != nil ? (self.desinfection_active ? "Yes" : "No") : "-")
        html += string.format("{s}DHW Booster Active{m}%s{e}", self.booster_active != nil ? (self.booster_active ? "Yes" : "No") : "-")

        var last_disinfection_text = "-"
        if (persist.has("last_disinfection_time"))
            var last_disinfection_time = persist.last_disinfection_time
            if (last_disinfection_time != nil)
                last_disinfection_text = tasmota.strftime("%Y-%m-%d %H:%M", last_disinfection_time)
            end
        end
        html += string.format("{s}Last Disinfection{m}%s{e}", last_disinfection_text)

        # Temperatures & Sensors with "-" fallback
        html += string.format("{s}Circuit1 Setpoint{m}%s{e}", self.circuit1_setpoint != nil ? string.format("%.1f °C", self.circuit1_setpoint * 0.1) : "-")
        html += string.format("{s}Circuit1 Shift{m}%s{e}", self.circuit1_shift != nil ? string.format("%d °C", self.circuit1_shift) : "-")
        html += string.format("{s}Inlet Temperature{m}%s{e}", self.inlet_temperature != nil ? string.format("%.1f °C", self.inlet_temperature * 0.1) : "-")
        html += string.format("{s}Outlet Temperature{m}%s{e}", self.outlet_temperature != nil ? string.format("%.1f °C", self.outlet_temperature * 0.1) : "-")
        html += string.format("{s}DHW Setpoint{m}%s{e}", self.dhw_setpoint != nil ? string.format("%d °C", self.dhw_setpoint * 0.1) : "-")
        html += string.format("{s}Boiler Temperature{m}%s{e}", self.boiler_temperature != nil ? string.format("%.1f °C", self.boiler_temperature * 0.1) : "-")
        html += string.format("{s}Boiler Bottom Temperature{m}%s{e}", self.boiler_bottom_temperature != nil ? string.format("%.1f °C", self.boiler_bottom_temperature * 0.1) : "-")
        html += string.format("{s}Water Pressure{m}%s{e}", self.water_pressure != nil ? string.format("%.1f bar", self.water_pressure * 0.1) : "-")
        html += string.format("{s}Water Flowrate{m}%s{e}", self.water_flowrate != nil ? string.format("%.1f l/min", self.water_flowrate * 0.1) : "-")
        html += string.format("{s}Compressor{m}%s{e}", self.compressor_frequency != nil ? string.format("%d Hz", self.compressor_frequency) : "-")
        html += string.format("{s}Output Power{m}%s{e}", self.output_power != nil ? string.format("%d W", self.output_power) : "-")
        html += string.format("{s}Outside Temperature{m}%s{e}", self.outside_temperature != nil ? string.format("%.1f °C", self.outside_temperature * 0.1) : "-")

        tasmota.web_send_decimal(html)
    end
    
    def json_append()
        var data = {
            "Mode": self.operation_mode,
            "OutsideTemp": self.outside_temperature != nil ? self.outside_temperature / 10.0 : nil,
            "InletTemp": self.inlet_temperature != nil ? self.inlet_temperature / 10.0 : nil,
            "OutletTemp": self.outlet_temperature != nil ? self.outlet_temperature / 10.0 : nil,
            "DhwSetpoint": self.dhw_setpoint != nil ? self.dhw_setpoint / 10.0 : nil,
            "BoilerTemp": self.boiler_temperature != nil ? self.boiler_temperature / 10.0 : nil,
            "BoilerBottomTemp": self.boiler_bottom_temperature != nil ? self.boiler_bottom_temperature / 10.0 : nil,
            "FlowRate": self.water_flowrate != nil ? self.water_flowrate / 10.0 : nil,
            "Pressure": self.water_pressure != nil ? self.water_pressure / 10.0 : nil,
            "CompressorFreq": self.compressor_frequency,
            "ThermostatLivingRoom": self.switchinput_livingroom,
            "ThermostatBathroom": self.switchinput_bathroom
        }
        # Serialize the dictionary to a JSON chunk prefixing it with a separator comma
        var msg = string.format(",\"HP_Controller\":%s", json.dump(data))
        tasmota.response_append(msg)
    end

    # run_pump enables the pump once a day to prevent them getting stuck
    def run_pump()
        if (self.pump_run)
            tasmota.set_timer(86400000, def () self.run_pump() end)
            self.pump_run = false
        else
            tasmota.set_timer(300000, def () self.run_pump() end)
            self.pump_run = true
        end
    end
    
    def mqtt_disconnected_timer()
        if (!mqtt.connected())
            self.mqtt_emergency_stop("0")
            self.mqtt_dhw_stop("0")
            self.mqtt_heatcool_mode("switch")
            self.remote_heat_request = false
            self.mqtt_energy_state("2")
        end    
    end
end

var controller = HeatPumpController()
tasmota.add_driver(controller)
